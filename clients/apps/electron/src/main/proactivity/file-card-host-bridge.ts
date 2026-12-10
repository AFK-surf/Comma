// Main's end of `ProactiveFileCardHost`, the native non-activating panel that shows lane F's card beside the focused
// input box. One JSON object per line on the host's stdin and stdout:
//   Main → Host: show (`preview` for Settings' sample), reposition (the box moved or grew: move, no replay),
//                updateMode, hide (`immediate` with no exit animation), quit
//   Host → Main: ready, shown (the card is on screen), skipped (it never showed), closed (it left on its own),
//                action (attach | copy | drag_started | dismiss)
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
  targetWindowNumber: number;
  appearance: "system" | "light" | "dark";
  /** Settings' sample card: no file behind it (`filePath` is empty), so it can be neither dragged nor dropped. */
  preview?: boolean;
  /** The close button's label, in the app's language. */
  dismissLabel?: string;
  /** The card leaves by itself after this long without the pointer on it, and says `closed` with `timeout`. */
  autoDismissMs?: number;
}
export type MainToFileCardHost =
  | FileCardShow
  | {
      type: "updateMode";
      cardId: string;
      actionMode: "copy_or_drag";
      primaryActionLabel: string;
      notice: string;
    }
  | { type: "reposition"; cardId: string; anchorRect: FileCardRect }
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
      type: z.enum(["skipped", "closed"]),
      cardId: z.string().min(1).max(128),
      reason: z.string().max(64),
    })
    .strict(),
]);
export type FileCardHostMessage = z.infer<typeof fileCardHostMessageSchema>;
export type FileCardAction = Extract<FileCardHostMessage, { type: "action" }>["action"];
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
  #process: FileCardHostProcess | undefined;
  #ready = false;
  /** Lines written before the host said ready (only the latest card matters). */
  #queue: string[] = [];

  constructor({
    executablePath,
    spawnHost = spawnFileCardHostProcess,
    onEvent,
  }: {
    executablePath: string;
    spawnHost?: SpawnFileCardHost;
    onEvent: (event: FileCardHostEvent) => void;
  }) {
    this.#executablePath = executablePath;
    this.#spawn = spawnHost;
    this.#onEvent = onEvent;
  }

  get running() {
    return this.#process !== undefined;
  }

  show(card: Omit<FileCardShow, "type">) {
    this.#send({ type: "show", ...card });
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
  reposition(cardId: string, anchorRect: FileCardRect) {
    if (!this.#process) return;
    this.#send({ type: "reposition", cardId, anchorRect });
  }

  /** Hides a card (`immediate`: no exit animation); never starts the host for it. */
  hide(cardId: string, { immediate = false }: { immediate?: boolean } = {}) {
    if (!this.#process) return;
    this.#send({ type: "hide", cardId, ...(immediate ? { immediate: true } : {}) });
  }

  /** Asks the host to quit and forgets it. */
  quit() {
    const process = this.#process;
    if (!process) return;
    this.#process = undefined;
    this.#ready = false;
    this.#queue = [];
    process.write(`${JSON.stringify({ type: "quit" })}\n`);
  }

  #send(message: MainToFileCardHost) {
    const line = `${JSON.stringify(message)}\n`;
    const process = this.#ensure();
    if (!process) {
      // No host: a card that was to show never will.
      if (message.type === "show") this.#onEvent({ type: "exited" });
      return;
    }
    if (this.#ready) process.write(line);
    else {
      // A hide before ready cancels the queued show; a newer show replaces it.
      if (message.type === "show" || message.type === "hide") this.#queue = [];
      if (message.type !== "hide") this.#queue.push(line);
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
        for (const queued of this.#queue.splice(0)) process.write(queued);
        return;
      }
      this.#onEvent(parsed.data);
    });
    process.onExit(() => {
      if (this.#process !== process) return;
      this.#process = undefined;
      this.#ready = false;
      this.#queue = [];
      this.#onEvent({ type: "exited" });
    });
    return process;
  }
}
