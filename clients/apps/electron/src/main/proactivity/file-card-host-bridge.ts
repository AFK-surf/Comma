// The macOS host renders cards and proposal rows. Only its receipt can charge a display.
import { spawn, type ChildProcessWithoutNullStreams } from "node:child_process";
import { dirname } from "node:path";
import log from "electron-log/main";
import { z } from "zod";
import type { AnchorType, LocalWritingIntent } from "./anchor-trigger";

export interface FileCardRect {
  x: number;
  y: number;
  width: number;
  height: number;
}

export type FileCardActionMode = "attach" | "copy_or_drag";

export type FileCardAnchoredPlacement = {
  kind: "inside";
  avoidRect: FileCardRect | null;
};

export type FileCardPlacement = FileCardAnchoredPlacement | "windowCorner";

interface FileCardShowBase {
  type: "show";
  cardId: string;
  fileName: string;
  fileExtension: string;
  fileKind: "file" | "image";
  filePath: string;
  reason: string;
  sourceLabel: string;
  ageLabel: string;
  thumbnailPngBase64: string | null;
  actionMode: FileCardActionMode;
  primaryActionLabel: string;
  appearance: "system" | "light" | "dark";
  preview?: boolean;
  dismissLabel?: string;
  autoDismissMs?: number;
}

export interface FileCardShowAnchored extends FileCardShowBase {
  anchorRect: FileCardRect;
  placement?: FileCardAnchoredPlacement | undefined;
  targetWindowNumber: number;
}

export interface FileCardShowWindowCorner extends FileCardShowBase {
  placement: "windowCorner";
  anchorRect?: never;
  targetWindowNumber?: never;
}

export type FileCardShow = FileCardShowAnchored | FileCardShowWindowCorner;
export type FileCardShowInput =
  | Omit<FileCardShowAnchored, "type">
  | Omit<FileCardShowWindowCorner, "type">;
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
  artifactKind?: "prd" | "image" | "demo";
  deliverableFormat?: LocalWritingIntent;
  intentOnly?: boolean;
  siteHost?: string;
  intentEpoch: string;
  sourceKind: AnchorType;
  state?: "applying" | "failed" | "created";
  statusText?: string;
  autoDismissMs?: number;
}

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
  items: ProactiveProposalFloatItem[];
  undoBanner?: ProactiveProposalUndoBanner;
  anchorRect: FileCardRect;
  selectionBounds?: FileCardRect;
  targetWindowNumber: number;
  appearance: "system" | "light" | "dark";
  locale?: string;
  canPause?: boolean;
}

export interface ProposalPreviewWire {
  itemId: string;
  mailKey?: string;
  draftId?: string;
  draftRev?: number;
  title?: string;
  deliverableFormat?: LocalWritingIntent;
  artifactKind?: "prd" | "image" | "demo";
  siteHost?: string;
  bodyMarkdown?: string;
  streaming?: boolean;
  verified?: boolean;
  steerBusy?: boolean;
  steerError?: string;
}

export type MainToFileCardHost =
  | FileCardShow
  | ProactiveProposalsShow
  | ({ type: "showProposalPreview" } & ProposalPreviewWire)
  | ({ type: "updateProposalPreview" } & ProposalPreviewWire)
  | { type: "collapseProposalPreview" }
  | { type: "proposalCopied"; itemId: string }
  | { type: "hideProposals"; immediate?: boolean }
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
  | { type: "updateThumbnail"; cardId: string; thumbnailPngBase64: string }
  | {
      type: "reposition";
      cardId: string;
      anchorRect: FileCardRect;
      placement?: FileCardAnchoredPlacement | undefined;
    }
  | {
      type: "reposition";
      cardId: string;
      placement: "windowCorner";
    }
  | { type: "hide"; cardId: string; immediate?: boolean }
  | { type: "ocrImage"; requestId: string; path: string }
  | { type: "quit" };

export const fileCardHostMessageSchema = z.union([
  z.strictObject({ type: z.literal("ready") }),
  z.strictObject({
    type: z.literal("action"),
    cardId: z.string().min(1).max(128),
    action: z.enum([
      "attach",
      "copy",
      "drag_started",
      "drag_completed",
      "drag_cancelled",
      "dismiss",
    ]),
  }),
  z.strictObject({ type: z.literal("shown"), cardId: z.string().min(1).max(128) }),
  z
    .strictObject({
      type: z.literal("proposalAction"),
      action: z.enum([
        "preview",
        "apply",
        "dismiss",
        "undo_discard",
        "open_task",
        "pop_out",
        "copy_draft",
        "insert_back",
        "create_task",
        "steer",
        "collapse",
        "pause_30m",
        "mute_site",
      ]),
      itemId: z.string().min(1).max(128).optional(),
      mailKey: z.string().min(1).max(256).optional(),
      draftId: z.string().min(1).max(128).optional(),
      draftRev: z.number().int().nonnegative().optional(),
      rowGeneration: z.number().int().nonnegative().optional(),
      instruction: z
        .string()
        .min(1)
        .max(500)
        .refine((s) => Buffer.byteLength(s, "utf8") <= 500 && !s.includes("\0"))
        .optional(),
      siteHost: z.string().min(1).max(160).optional(),
    })
    .refine(
      (msg) =>
        (msg.action !== "steer" || msg.instruction !== undefined) &&
        (msg.action !== "mute_site" || msg.siteHost !== undefined)
    ),
  z.strictObject({
    type: z.literal("proposalsHeld"),
    items: z
      .array(
        z.strictObject({
          itemId: z.string().min(1).max(128),
          mailKey: z.string().min(1).max(256).optional(),
          remainingMs: z.number().int().nonnegative(),
        })
      )
      .min(1)
      .max(8),
  }),
  z.strictObject({
    type: z.literal("proposalClosed"),
    itemId: z.string().min(1).max(128),
    mailKey: z.string().min(1).max(256).optional(),
    reason: z.string().max(64),
  }),
  z.strictObject({
    type: z.enum(["skipped", "closed"]),
    cardId: z.string().min(1).max(128),
    reason: z.string().max(64),
  }),
  z.strictObject({
    type: z.literal("ocrResult"),
    requestId: z.string().min(1).max(64),
    text: z.string().max(480).nullable(),
  }),
]);
export type FileCardHostMessage = z.infer<typeof fileCardHostMessageSchema>;
export type FileCardAction = Extract<FileCardHostMessage, { type: "action" }>["action"];
export type ProposalActionEvent = Extract<
  FileCardHostMessage,
  { type: "proposalAction" }
>;
export type ProposalsHeldEvent = Extract<
  FileCardHostMessage,
  { type: "proposalsHeld" }
>;
export type ProposalClosedEvent = Extract<
  FileCardHostMessage,
  { type: "proposalClosed" }
>;
export type FileCardHostEvent =
  | Exclude<FileCardHostMessage, { type: "ready" }>
  | { type: "exited" };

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
  let stderrBuf = "";
  child.stderr.setEncoding("utf8");
  child.stderr.on("data", (chunk: string) => {
    stderrBuf += chunk;
    let nl = stderrBuf.indexOf("\n");
    while (nl >= 0) {
      const line = stderrBuf.slice(0, nl).trim();
      stderrBuf = stderrBuf.slice(nl + 1);
      if (line.startsWith("[windowCorner]")) log.info("[file-card-host]", line);
      nl = stderrBuf.indexOf("\n");
    }
    if (stderrBuf.length > 4096) stderrBuf = "";
  });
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
  #queue: { line: string; cardId?: string; deadlineMonoMs?: number }[] = [];
  #queuedProposals: string | undefined;
  #queuedOcr: string[] = [];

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

  prewarm() {
    void this.#ensure();
  }

  show(card: FileCardShowInput, options?: { deadlineMonoMs?: number }) {
    this.#send({ type: "show", ...card }, options?.deadlineMonoMs);
  }

  updateThumbnail(cardId: string, thumbnailPngBase64: string) {
    if (!this.#process) return;
    this.#send({ type: "updateThumbnail", cardId, thumbnailPngBase64 });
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

  reposition(
    cardId: string,
    anchorRect: FileCardRect,
    placement?: FileCardAnchoredPlacement
  ) {
    if (!this.#process) return;
    this.#send({
      type: "reposition",
      cardId,
      anchorRect,
      ...(placement ? { placement } : {}),
    });
  }

  hide(cardId: string, { immediate = false }: { immediate?: boolean } = {}) {
    if (!this.#process) return;
    this.#send({ type: "hide", cardId, ...(immediate ? { immediate: true } : {}) });
  }

  showProposals(proposals: Omit<ProactiveProposalsShow, "type">) {
    const line = `${JSON.stringify({ type: "showProposals", ...proposals } satisfies MainToFileCardHost)}\n`;
    const process = this.#ensure();
    if (!process) return;
    if (this.#ready) process.write(line);
    else this.#queuedProposals = line;
  }

  repositionProposals(anchorRect: FileCardRect, targetWindowNumber: number) {
    if (!this.#process || !this.#ready) return;
    this.#process.write(
      `${JSON.stringify({ type: "repositionProposals", anchorRect, targetWindowNumber } satisfies MainToFileCardHost)}\n`
    );
  }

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

  showProposalPreview(preview: ProposalPreviewWire) {
    if (!this.#process || !this.#ready) return;
    this.#process.write(
      `${JSON.stringify({ type: "showProposalPreview", ...preview } satisfies MainToFileCardHost)}\n`
    );
  }

  updateProposalPreview(preview: ProposalPreviewWire) {
    if (!this.#process || !this.#ready) return;
    this.#process.write(
      `${JSON.stringify({ type: "updateProposalPreview", ...preview } satisfies MainToFileCardHost)}\n`
    );
  }

  collapseProposalPreview() {
    if (!this.#process || !this.#ready) return;
    this.#process.write(
      `${JSON.stringify({ type: "collapseProposalPreview" } satisfies MainToFileCardHost)}\n`
    );
  }

  proposalCopied(itemId: string) {
    if (!this.#process || !this.#ready) return;
    this.#process.write(
      `${JSON.stringify({ type: "proposalCopied", itemId } satisfies MainToFileCardHost)}\n`
    );
  }

  ocrImage(requestId: string, path: string) {
    const line = `${JSON.stringify({ type: "ocrImage", requestId, path } satisfies MainToFileCardHost)}\n`;
    const process = this.#ensure();
    if (!process) {
      this.#onEvent({ type: "ocrResult", requestId, text: null });
      return;
    }
    if (this.#ready) process.write(line);
    else this.#queuedOcr.push(line);
  }

  dropPendingOcr() {
    this.#queuedOcr = [];
  }

  quit() {
    const process = this.#process;
    if (!process) return;
    this.#process = undefined;
    this.#ready = false;
    this.#queue = [];
    this.#queuedProposals = undefined;
    this.#queuedOcr = [];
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
        for (const ocrLine of this.#queuedOcr.splice(0)) process.write(ocrLine);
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
      this.#queuedOcr = [];
      this.#onEvent({ type: "exited" });
    });
    return process;
  }
}
