// Main's end of `ProactiveFileCardHost`, the native non-activating panel that shows lane F's card beside the focused
// input box. One JSON object per line on the host's stdin and stdout:
//   Main → Host: show (`preview` for Settings' sample), reposition (the box moved or grew: move, no replay),
//                updateMode, hide (`immediate` with no exit animation), quit;
//                showProposals / hideProposals: lanes R and T's floating rows (1–3, and a discard's undo), beside the
//                focused window, apart from the file card; repositionProposals: their window moved (geometry only)
//   Host → Main: ready, shown (the card is on screen), skipped (it never showed), closed (it left on its own),
//                action (attach | copy | drag_started | dismiss), proposalAction (preview | apply | dismiss |
//                undo_discard | open_task on a proposal row), proposalClosed (a row's `autoDismissMs` ran out and
//                it left the screen), proposalsHeld (the pointer holds rows: their time left once let go)
// The host starts on the first card and stays until the sensor stops; a host that exits is started again on the next
// card. Nothing here ever activates a window or takes focus: that is the panel's own contract.
import { spawn, type ChildProcessWithoutNullStreams } from "node:child_process";
import { dirname } from "node:path";
import { z } from "zod";

export interface FileCardRect {
  x: number;
  y: number;
  width: number;
  height: number;
}

export type FileCardActionMode = "attach" | "copy_or_drag";

/**
 * Where the card sits against `anchorRect`. Absent: on its top-right outer corner (a chat composer, whose outside is
 * the conversation). `inside`: inside its bottom-right corner, or its top-right one, clear of `avoidRect` (a mail
 * body, whose outside is the format bar and the header fields).
 */
export type FileCardPlacement = { kind: "inside"; avoidRect: FileCardRect | null };

export interface FileCardShow {
  type: "show";
  cardId: string;
  fileName: string;
  /** Upper-case extension label, such as `PDF`. */
  fileExtension: string;
  fileKind: "file" | "image";
  filePath: string;
  reason: string;
  sourceLabel: string;
  ageLabel: string;
  thumbnailPngBase64: string | null;
  actionMode: FileCardActionMode;
  primaryActionLabel: string;
  anchorRect: FileCardRect;
  placement?: FileCardPlacement;
  targetWindowNumber: number;
  appearance: "system" | "light" | "dark";
  /** Settings' sample card: no file behind it (`filePath` is empty), so it can be neither dragged nor dropped. */
  preview?: boolean;
  /** The close button's label, in the app's language. */
  dismissLabel?: string;
  /** The card leaves by itself after this long without the pointer on it, and says `closed` with `timeout`. */
  autoDismissMs?: number;
}
/** One of lanes R and T's rows (tr-orchestrator.ts): a proposal, never its draft's text. */
export interface ProactiveProposalFloatItem {
  id: string;
  mailKey: string;
  lane: "R" | "T";
  title: string;
  subtitle: string;
  primaryActionLabel: string;
  dismissLabel: string;
  draftId?: string;
  draftRev?: number;
  intentEpoch: string;
  sourceKind: "slack" | "github" | "github_run" | "linear" | "notion" | "drive";
  /**
   * Its Apply is on its way, failed (`statusText` says why, briefly), or made its Task (`created`: its primary action
   * opens it, `open_task`).
   */
  state?: "applying" | "failed" | "created";
  statusText?: string;
  /**
   * How long the row stays while no one holds it: the card host counts it (paused while the pointer is on a row's
   * control or presses it; a later show of the same `id` keeps counting, another `state` or `autoDismissMs` starts
   * again), then takes the row down and says `proposalClosed` (`timeout`). Absent: it stays until Main takes it.
   */
  autoDismissMs?: number;
}

/** The 10-second, non-blocking undo of a discarded draft. */
export interface ProactiveProposalUndoBanner {
  draftId: string;
  draftRev: number;
  rowGeneration: number;
  label: string;
  undoLabel: string;
  remainingMs: number;
}

export interface ProactiveProposalsShow {
  type: "showProposals";
  /** 0..3 rows; none only while an undo is up. */
  items: ProactiveProposalFloatItem[];
  undoBanner?: ProactiveProposalUndoBanner;
  /** The focused window's frame (the main display's visible area when unknown). */
  anchorRect: FileCardRect;
  /** The focused window's CGWindowID; 0 when unknown. */
  targetWindowNumber: number;
  appearance: "system" | "light" | "dark";
}

export type MainToFileCardHost =
  | FileCardShow
  | ProactiveProposalsShow
  | { type: "hideProposals"; immediate?: boolean }
  /** The rows' window moved or was resized: only the geometry (the rows follow it at once, nothing replayed). */
  | {
      type: "repositionProposals";
      anchorRect: FileCardRect;
      targetWindowNumber: number;
    }
  | {
      type: "updateMode";
      cardId: string;
      actionMode: "copy_or_drag";
      primaryActionLabel: string;
      notice: string;
    }
  | {
      type: "reposition";
      cardId: string;
      anchorRect: FileCardRect;
      placement?: FileCardPlacement;
    }
  | { type: "hide"; cardId: string; immediate?: boolean }
  | { type: "quit" };

export const fileCardHostMessageSchema = z.union([
  z.object({ type: z.literal("ready") }).strict(),
  z
    .object({
      type: z.literal("action"),
      cardId: z.string().min(1).max(128),
      action: z.enum(["attach", "copy", "drag_started", "dismiss"]),
    })
    .strict(),
  z.object({ type: z.literal("shown"), cardId: z.string().min(1).max(128) }).strict(),
  z
    .object({
      type: z.literal("proposalAction"),
      action: z.enum(["preview", "apply", "dismiss", "undo_discard", "open_task"]),
      itemId: z.string().min(1).max(128).optional(),
      mailKey: z.string().min(1).max(256).optional(),
      draftId: z.string().min(1).max(128).optional(),
      draftRev: z.number().int().positive().optional(),
      rowGeneration: z.number().int().nonnegative().optional(),
    })
    .strict(),
  z
    .object({
      type: z.literal("proposalsHeld"),
      items: z
        .array(
          z
            .object({
              itemId: z.string().min(1).max(128),
              mailKey: z.string().min(1).max(256).optional(),
              remainingMs: z.number().int().nonnegative(),
            })
            .strict()
        )
        .min(1)
        .max(8),
    })
    .strict(),
  z
    .object({
      type: z.literal("proposalClosed"),
      itemId: z.string().min(1).max(128),
      mailKey: z.string().min(1).max(256).optional(),
      reason: z.string().max(64),
    })
    .strict(),
  z
    .object({
      type: z.enum(["skipped", "closed"]),
      cardId: z.string().min(1).max(128),
      reason: z.string().max(64),
    })
    .strict(),
]);
export type FileCardHostMessage = z.infer<typeof fileCardHostMessageSchema>;
export type FileCardAction = Extract<FileCardHostMessage, { type: "action" }>["action"];
export type ProposalActionEvent = Extract<
  FileCardHostMessage,
  { type: "proposalAction" }
>;
/** The pointer holds rows on the card host: each one's time left once let go. */
export type ProposalsHeldEvent = Extract<
  FileCardHostMessage,
  { type: "proposalsHeld" }
>;
/** A row's time ran out and the card host took it down (`autoDismissMs`). */
export type ProposalClosedEvent = Extract<
  FileCardHostMessage,
  { type: "proposalClosed" }
>;
/** What the host tells Main about a card, and `exited` when the host process is gone with whatever it showed. */
export type FileCardHostEvent =
  | Exclude<FileCardHostMessage, { type: "ready" }>
  | { type: "exited" };

/** A running host process, or a test's stand-in. */
export interface FileCardHostProcess {
  write(line: string): void;
  onLine(listener: (line: string) => void): void;
  onExit(listener: () => void): void;
  kill(): void;
}

export type SpawnFileCardHost = (executablePath: string) => FileCardHostProcess;

export function spawnFileCardHostProcess(executablePath: string): FileCardHostProcess {
  const child: ChildProcessWithoutNullStreams = spawn(executablePath, [], {
    cwd: dirname(executablePath),
    stdio: ["pipe", "pipe", "pipe"],
  });
  const lines: ((line: string) => void)[] = [];
  let buffer = "";
  child.stdout.setEncoding("utf8");
  child.stdout.on("data", (chunk: string) => {
    buffer += chunk;
    let newline = buffer.indexOf("\n");
    while (newline >= 0) {
      const line = buffer.slice(0, newline);
      buffer = buffer.slice(newline + 1);
      if (line.trim()) for (const listener of lines) listener(line);
      newline = buffer.indexOf("\n");
    }
    if (buffer.length > 64 * 1024) buffer = "";
  });
  child.stderr.resume();
  child.stdin.on("error", () => undefined);
  child.on("error", () => undefined);
  return {
    write: (line) => {
      if (child.stdin.writable) child.stdin.write(line);
    },
    onLine: (listener) => lines.push(listener),
    onExit: (listener) => {
      let done = false;
      const once = () => {
        if (done) return;
        done = true;
        listener();
      };
      // A missing binary errors without exiting.
      child.once("exit", once);
      child.once("error", once);
    },
    kill: () => child.kill(),
  };
}

export class FileCardHostBridge {
  readonly #executablePath: string;
  readonly #spawn: SpawnFileCardHost;
  readonly #onEvent: (event: FileCardHostEvent) => void;
  readonly #nowMono: () => number;
  #process: FileCardHostProcess | undefined;
  #ready = false;
  /** Lines written before the host said ready (only the latest card matters). */
  #queue: { line: string; cardId?: string; deadlineMonoMs?: number }[] = [];
  /** The latest proposal rows written before the host said ready, kept apart from the card's. */
  #queuedProposals: string | undefined;

  constructor({
    executablePath,
    spawnHost = spawnFileCardHostProcess,
    onEvent,
    nowMono = () => performance.now(),
  }: {
    executablePath: string;
    spawnHost?: SpawnFileCardHost;
    onEvent: (event: FileCardHostEvent) => void;
    nowMono?: () => number;
  }) {
    this.#executablePath = executablePath;
    this.#spawn = spawnHost;
    this.#onEvent = onEvent;
    this.#nowMono = nowMono;
  }

  get running() {
    return this.#process !== undefined;
  }

  show(card: Omit<FileCardShow, "type">, options?: { deadlineMonoMs?: number }) {
    this.#send({ type: "show", ...card }, options?.deadlineMonoMs);
  }

  updateMode(cardId: string, primaryActionLabel: string, notice: string) {
    this.#send({
      type: "updateMode",
      cardId,
      actionMode: "copy_or_drag",
      primaryActionLabel,
      notice,
    });
  }

  /** Moves a shown card to the box's new frame, with no entrance replayed; never starts the host for it. */
  reposition(cardId: string, anchorRect: FileCardRect, placement?: FileCardPlacement) {
    if (!this.#process) return;
    this.#send({
      type: "reposition",
      cardId,
      anchorRect,
      ...(placement ? { placement } : {}),
    });
  }

  /** Hides a card (`immediate`: no exit animation); never starts the host for it. */
  hide(cardId: string, { immediate = false }: { immediate?: boolean } = {}) {
    if (!this.#process) return;
    this.#send({ type: "hide", cardId, ...(immediate ? { immediate: true } : {}) });
  }

  /** Shows (or replaces) lanes R and T's rows; starts the host when it is not running. */
  showProposals(proposals: Omit<ProactiveProposalsShow, "type">) {
    const line = `${JSON.stringify({ type: "showProposals", ...proposals } satisfies MainToFileCardHost)}\n`;
    const process = this.#ensure();
    if (!process) return;
    if (this.#ready) process.write(line);
    else this.#queuedProposals = line;
  }

  /** Moves the rows with their window; never starts the host, and before it is ready the next show places them. */
  repositionProposals(anchorRect: FileCardRect, targetWindowNumber: number) {
    if (!this.#process || !this.#ready) return;
    this.#process.write(
      `${JSON.stringify({ type: "repositionProposals", anchorRect, targetWindowNumber } satisfies MainToFileCardHost)}\n`
    );
  }

  /** Takes the rows away (`immediate`: no exit animation); never starts the host for it. */
  hideProposals({ immediate = false }: { immediate?: boolean } = {}) {
    if (!this.#process) return;
    if (!this.#ready) {
      this.#queuedProposals = undefined;
      return;
    }
    this.#process.write(
      `${JSON.stringify({ type: "hideProposals", ...(immediate ? { immediate: true } : {}) } satisfies MainToFileCardHost)}\n`
    );
  }

  /** Asks the host to quit and forgets it. */
  quit() {
    const process = this.#process;
    if (!process) return;
    this.#process = undefined;
    this.#ready = false;
    this.#queue = [];
    this.#queuedProposals = undefined;
    process.write(`${JSON.stringify({ type: "quit" })}\n`);
  }

  #writeOrSkip(
    process: FileCardHostProcess,
    item: { line: string; cardId?: string; deadlineMonoMs?: number }
  ) {
    if (item.deadlineMonoMs !== undefined && this.#nowMono() > item.deadlineMonoMs) {
      if (item.cardId)
        this.#onEvent({ type: "skipped", cardId: item.cardId, reason: "t1_late" });
      return;
    }
    process.write(item.line);
  }

  #send(message: MainToFileCardHost, deadlineMonoMs?: number) {
    const item = {
      line: `${JSON.stringify(message)}\n`,
      ...(message.type === "show" ? { cardId: message.cardId } : {}),
      ...(deadlineMonoMs !== undefined ? { deadlineMonoMs } : {}),
    };
    const process = this.#ensure();
    if (!process) {
      // No host: a card that was to show never will.
      if (message.type === "show") this.#onEvent({ type: "exited" });
      return;
    }
    if (this.#ready) this.#writeOrSkip(process, item);
    else {
      // A hide before ready cancels the queued show; a newer show replaces it.
      if (message.type === "show" || message.type === "hide") this.#queue = [];
      if (message.type !== "hide") this.#queue.push(item);
    }
  }

  #ensure(): FileCardHostProcess | undefined {
    if (this.#process) return this.#process;
    let process: FileCardHostProcess;
    try {
      process = this.#spawn(this.#executablePath);
    } catch {
      return undefined;
    }
    this.#process = process;
    this.#ready = false;
    process.onLine((line) => {
      if (this.#process !== process) return;
      let value: unknown;
      try {
        value = JSON.parse(line);
      } catch {
        return;
      }
      const parsed = fileCardHostMessageSchema.safeParse(value);
      if (!parsed.success) return;
      if (parsed.data.type === "ready") {
        this.#ready = true;
        for (const queued of this.#queue.splice(0)) this.#writeOrSkip(process, queued);
        if (this.#queuedProposals) process.write(this.#queuedProposals);
        this.#queuedProposals = undefined;
        return;
      }
      this.#onEvent(parsed.data);
    });
    process.onExit(() => {
      if (this.#process !== process) return;
      this.#process = undefined;
      this.#ready = false;
      this.#queue = [];
      this.#queuedProposals = undefined;
      this.#onEvent({ type: "exited" });
    });
    return process;
  }
}
