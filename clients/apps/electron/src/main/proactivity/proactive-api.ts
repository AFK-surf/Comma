// Validate wire data here. A lost response cannot prove that an Apply had no effect.
import {
  sessionPresenceExpectationHeader,
  type SessionProductLease,
} from "@comma/session-contract";
import {
  decodeValidatedImage,
  isValidDemoHtml,
  PROACTIVE_CLIENT_CAPABILITIES,
  PROACTIVE_DRAFT_MAX_BYTES,
  PROACTIVE_IMAGE_CAPTION_MAX_BYTES,
  proactiveImageMimeSchema,
  type LocalCliRuntime,
  type ProactiveDraftPreview,
  type ProactiveLane,
} from "@comma/native-bridge";
import { z } from "zod";

import {
  T1_BUDGET_MS,
  type FileDecidePort,
  type FileDecideRequest,
} from "./lane-f-engine";
import type { proxyCommaApiRequest } from "../protocol";
import {
  ANCHOR_TYPES,
  anchorTriggerBody,
  claimBody,
  LOCAL_WRITING_INTENTS,
  type AnchorTriggerBody,
  type AnchorType,
  type ClaimBody,
  type LocalWritingIntent,
} from "./anchor-trigger";
import { normalizeSiteHost } from "./scope-and-veto";

export const PROACTIVE_API_PREFIX = "/v1/comma/proactive";
export const CLIENT_CAPABILITIES_HEADER = "x-comma-client-capabilities";
export const PROACTIVE_IMAGE_CAPABILITY = "proactive-image";
export const PROACTIVE_DEMO_CAPABILITY = "proactive-demo";
export const MAX_PREVIEW_ANSWER_BYTES = 3_355_443;
export const SSE_MAX_FRAME_BYTES = 65_536;

export function normalizeDraftTitle(raw: string): string | null {
  if (Buffer.byteLength(raw, "utf8") > 2_048) return null;
  for (let i = 0; i < raw.length; i++) {
    const c = raw.charCodeAt(i);
    if (c < 0x20 || c === 0x7f) return null;
  }
  let out = "";
  let scalars = 0;
  let bytes = 0;
  for (const ch of raw) {
    const chBytes = Buffer.byteLength(ch, "utf8");
    if (scalars >= 160 || bytes + chBytes > 640) break;
    out += ch;
    scalars += 1;
    bytes += chBytes;
  }
  return out;
}

const draftTitleSchema = z.string().transform((raw, ctx) => {
  const normalized = normalizeDraftTitle(raw);
  if (normalized === null) {
    ctx.addIssue({ code: "custom", message: "invalid_title" });
    return z.NEVER;
  }
  return normalized;
});

const nonEmptyDraftTitleSchema = draftTitleSchema.refine((s) => s.length > 0);

export function mergeClientCapabilities(
  existing: string | readonly string[] | null | undefined,
  extra: readonly string[]
): string {
  const raw = typeof existing === "string" ? [existing] : (existing ?? []);
  const set = new Set<string>();
  for (const s of [...raw, ...extra])
    for (const p of s.split(",")) if (p.trim()) set.add(p.trim());
  return [...set].join(",");
}

export interface ExistingTaskCoordinates {
  taskId: string;
  groupId: string;
  conversationId: string;
}

export type ApiResult<T> =
  | { ok: true; value: T }
  | {
      ok: false;
      status: number;
      errorCode: string;
      retryable: boolean;
      noEffect: boolean;
      existingTask?: ExistingTaskCoordinates;
    };

const proposalWireSchema = z.looseObject({
  key: z.string().min(1).max(256),
  lane: z.enum(["R", "T"]),
  root_key: z.string().min(1).max(160),
  intent_epoch: z.string().min(1).max(128),
  draft_id: z.string().min(1).max(256).nullable().optional(),
  draft_rev: z.number().int().nonnegative().nullable().optional(),
  artifact_kind: z.enum(["prd", "image", "demo"]).nullable().optional(),
  deliverable_format: z.enum(LOCAL_WRITING_INTENTS).nullable().optional(),
  intent_only: z.boolean().optional(),
  site_host: z.string().max(160).nullable().optional(),
  title: nonEmptyDraftTitleSchema,
  source_kind: z.enum(ANCHOR_TYPES).optional(),
  source_url: z.string().max(2_048).nullable().optional(),
  evidence_rev: z.string().max(128).optional(),
  runs_on_default: z.enum(["sandbox", "station"]).optional(),
  expires_at_ms: z.number().int().nonnegative(),
  arrived_at_ms: z.number().int().nonnegative().optional(),
  require_at_anchor: z.boolean().optional(),
});

export interface ProposalWire {
  key: string;
  lane: ProactiveLane;
  rootKey: string;
  intentEpoch: string;
  draftId: string | null;
  draftRev: number | null;
  artifactKind?: "prd" | "image" | "demo";
  deliverableFormat?: LocalWritingIntent;
  intentOnly?: boolean;
  siteHost?: string;
  title: string;
  sourceKind?: AnchorType;
  expiresAtMs: number;
  requireAtAnchor?: boolean;
}

const triggerResponseSchema = z.looseObject({
  ok: z.boolean(),
  skipped_reason: z.string().max(64).nullable().optional(),
  root_key: z.string().min(1).max(160).nullable().optional(),
  lane: z.enum(["R", "T"]).nullable().optional(),
  proposal: proposalWireSchema.nullable().optional(),
});

export interface TriggerAnswer {
  ok: boolean;
  skippedReason: string | null;
  lane?: ProactiveLane | null;
  rootKey?: string | null;
  proposal: ProposalWire | null;
}

const leaseFields = {
  draft_id: z.string().min(1).max(256),
  draft_rev: z.number().int().positive(),
  row_generation: z.number().int().positive(),
  valid_until_ms: z.number().int().nonnegative(),
  expires_at_ms: z.number().int().nonnegative(),
  stale_unverified: z.boolean(),
  discussion_updated: z.boolean(),
};

const previewWireSchema = z.looseObject({
  ...leaseFields,
  root_key: z.string().min(1).max(160),
  mail_key: z.string().min(1).max(256),
  intent_epoch: z.string().min(1).max(128),
  title: draftTitleSchema,
  body_markdown: z.string(),
  artifact_kind: z.enum(["prd", "image", "demo"]).optional(),
  artifact_mime: z.union([proactiveImageMimeSchema, z.literal("text/html")]).optional(),
  image_base64: z.string().optional(),
  demo_html: z.string().optional(),
  lease_only: z.boolean().optional(),
  evidence_rev: z.string().max(128),
  snapshot_at_ms: z.number().int().nonnegative(),
  contributing_sources: z
    .array(
      z.looseObject({
        source_id: z.string().max(256),
        toolkit: z.string().max(128),
        label: z.string().max(256),
        url: z.string().max(2_048),
        read_status: z.enum(["verified", "unread"]),
      })
    )
    .max(16),
});

export const previewLeaseWireSchema = z
  .looseObject({
    lease_only: z.literal(true),
    ...leaseFields,
  })
  .refine(
    (d) =>
      d.body_markdown === undefined &&
      d.image_base64 === undefined &&
      d.demo_html === undefined
  )
  .transform((d) => ({
    leaseOnly: true as const,
    draftId: d.draft_id,
    draftRev: d.draft_rev,
    rowGeneration: d.row_generation,
    validUntilMs: d.valid_until_ms,
    expiresAtMs: d.expires_at_ms,
    staleUnverified: d.stale_unverified,
    discussionUpdated: d.discussion_updated,
  }));
export type ProactiveDraftPreviewLease = z.output<typeof previewLeaseWireSchema>;

const errorSchema = z.looseObject({
  error: z.string().max(64),
  retryable: z.boolean().optional(),
});

const existingTaskIdSchema = z
  .string()
  .min(1)
  .max(256)
  .regex(/^[A-Za-z0-9._:-]+$/u)
  .refine((value) => value !== "." && value !== "..");
const alreadyAcceptedTaskSchema = z.looseObject({
  error: z.literal("already_accepted"),
  task_id: existingTaskIdSchema,
  group_id: existingTaskIdSchema,
  conversation_id: existingTaskIdSchema,
});

const discardSchema = z.looseObject({
  ok: z.literal(true),
  row_generation: z.number().int().positive(),
  burn_at_ms: z.number().int().nonnegative(),
  undo_window_ms: z.number().int().nonnegative(),
});
const applyTaskSchema = z.looseObject({
  ok: z.literal(true),
  task_id: z.string().max(256),
  conversation_id: z.string().max(256),
  group_id: z.string().min(1).max(256).optional(),
  recovered: z.boolean().optional(),
});
const okSchema = z.looseObject({ ok: z.literal(true) });
const draftHandleItemSchema = z.looseObject({
  draft_id: z.string().min(1).max(256),
  draft_rev: z.number().int().positive(),
  root_key: z.string().min(1).max(160),
  mail_key: z.string().min(1).max(256),
  title: draftTitleSchema,
  expires_at_ms: z.number().int().nonnegative(),
});
const draftHandlesSchema = z.looseObject({
  drafts: z.array(z.unknown()).max(64),
});

export interface DraftHandle {
  draftId: string;
  draftRev: number;
  rootKey: string;
  mailKey: string;
  title: string;
  expiresAtMs: number;
}

const draftReadyEventSchema = z.looseObject({
  workspace_id: z.string().min(1).max(128),
  root_key: z.string().min(1).max(160),
  draft_id: z.string().min(1).max(256),
  draft_rev: z.number().int().positive(),
  artifact_kind: z.enum(["prd", "image", "demo"]).nullable().optional(),
  title: draftTitleSchema,
  expires_at_ms: z.number().int().nonnegative(),
});

export interface DraftReadyEvent {
  workspaceId: string;
  rootKey: string;
  draftId: string;
  draftRev: number;
  artifactKind?: "prd" | "image" | "demo";
  title: string;
  expiresAtMs: number;
}

export type ScopeMuteMode = "muted" | "brief_only" | "clear";

const sseChunkDataSchema = z.looseObject({
  delta: z.string(),
});

export interface SseFrame {
  event: string;
  data: string;
}

class SseProtocolError extends Error {
  constructor(message: string) {
    super(message);
    this.name = "SseProtocolError";
  }
}

/**
 * Pure incremental Server-Sent Events parser. Handles partial UTF-8 chunks,
 * CRLF/LF line endings, multi-line `data:` fields, and `: keepalive` comments.
 */
export class SseFrameParser {
  readonly #maxFrameBytes: number;
  readonly #maxDoneFrameBytes: number;
  #buffer = "";
  #event = "message";
  #eventSeen = false;
  #dataLines: string[] = [];
  #dataBytes = 0;

  constructor(options?: { maxFrameBytes?: number; maxDoneFrameBytes?: number }) {
    this.#maxFrameBytes = options?.maxFrameBytes ?? SSE_MAX_FRAME_BYTES;
    this.#maxDoneFrameBytes = options?.maxDoneFrameBytes ?? MAX_PREVIEW_ANSWER_BYTES;
  }

  #activeCap(): number {
    return this.#event === "done" ? this.#maxDoneFrameBytes : this.#maxFrameBytes;
  }

  #streamingCap(): number {
    return this.#eventSeen && this.#event !== "done"
      ? this.#maxFrameBytes
      : this.#maxDoneFrameBytes;
  }

  feed(chunk: string): SseFrame[] {
    if (!chunk) return [];
    this.#buffer += chunk;
    const frames: SseFrame[] = [];
    for (;;) {
      const nl = this.#buffer.indexOf("\n");
      if (nl === -1) {
        const cap = this.#streamingCap();
        const bufBytes = Buffer.byteLength(this.#buffer, "utf8");
        if (this.#buffer.startsWith("data:")) {
          const prefixBytes = this.#buffer.startsWith("data: ") ? 6 : 5;
          const pendingDataBytes = Math.max(0, bufBytes - prefixBytes);
          const sepBytes = this.#dataLines.length > 0 ? 1 : 0;
          if (this.#dataBytes + sepBytes + pendingDataBytes > cap) {
            throw new SseProtocolError("sse frame too large");
          }
        } else if (bufBytes > this.#maxDoneFrameBytes + 64) {
          throw new SseProtocolError("sse frame too large");
        }
        break;
      }
      let line = this.#buffer.slice(0, nl);
      this.#buffer = this.#buffer.slice(nl + 1);
      if (line.endsWith("\r")) line = line.slice(0, -1);
      if (line === "") {
        if (this.#dataLines.length > 0) {
          if (this.#dataBytes > this.#activeCap()) {
            throw new SseProtocolError("sse frame too large");
          }
          frames.push({
            event: this.#event,
            data: this.#dataLines.join("\n"),
          });
        }
        this.#event = "message";
        this.#eventSeen = false;
        this.#dataLines = [];
        this.#dataBytes = 0;
        continue;
      }
      if (line.startsWith(":")) continue;
      const colon = line.indexOf(":");
      const field = colon === -1 ? line : line.slice(0, colon);
      let value = colon === -1 ? "" : line.slice(colon + 1);
      if (value.startsWith(" ")) value = value.slice(1);
      if (field === "event") {
        this.#event = value || "message";
        this.#eventSeen = true;
        if (this.#dataBytes > this.#activeCap()) {
          throw new SseProtocolError("sse frame too large");
        }
      } else if (field === "data") {
        this.#dataBytes +=
          Buffer.byteLength(value, "utf8") + (this.#dataLines.length > 0 ? 1 : 0);
        if (this.#dataBytes > this.#streamingCap()) {
          throw new SseProtocolError("sse frame too large");
        }
        this.#dataLines.push(value);
      }
    }
    return frames;
  }

  flush(): SseFrame[] {
    if (this.#buffer.length > 0) {
      const rest = this.#buffer;
      this.#buffer = "";
      return this.feed(`${rest}\n\n`);
    }
    if (this.#dataLines.length > 0) {
      if (this.#dataBytes > this.#activeCap()) {
        throw new SseProtocolError("sse frame too large");
      }
      const frame = { event: this.#event, data: this.#dataLines.join("\n") };
      this.#event = "message";
      this.#eventSeen = false;
      this.#dataLines = [];
      this.#dataBytes = 0;
      return [frame];
    }
    return [];
  }
}

export function parseDraftReadyEvent(rawJson: string): DraftReadyEvent | null {
  let json: unknown;
  try {
    json = JSON.parse(rawJson);
  } catch {
    return null;
  }
  const parsed = draftReadyEventSchema.safeParse(json);
  if (!parsed.success) return null;
  return {
    workspaceId: parsed.data.workspace_id,
    rootKey: parsed.data.root_key,
    draftId: parsed.data.draft_id,
    draftRev: parsed.data.draft_rev,
    ...(parsed.data.artifact_kind ? { artifactKind: parsed.data.artifact_kind } : {}),
    title: parsed.data.title,
    expiresAtMs: parsed.data.expires_at_ms,
  };
}

export type ApplyTargetWire =
  | { kind: "sandbox" }
  | {
      kind: "station";
      device_id: string;
      runtime: LocalCliRuntime;
      target_dir: string;
      action_generation: string;
    };

function proposalOf(wire: z.infer<typeof proposalWireSchema>): ProposalWire {
  const siteHost = normalizeSiteHost(wire.site_host);
  return {
    key: wire.key,
    lane: wire.lane,
    rootKey: wire.root_key,
    intentEpoch: wire.intent_epoch,
    draftId: wire.draft_id ?? null,
    draftRev: wire.draft_rev && wire.draft_rev > 0 ? wire.draft_rev : null,
    ...(wire.artifact_kind ? { artifactKind: wire.artifact_kind } : {}),
    ...(wire.deliverable_format ? { deliverableFormat: wire.deliverable_format } : {}),
    ...(wire.intent_only ? { intentOnly: true } : {}),
    ...(siteHost ? { siteHost } : {}),
    title: wire.title,
    ...(wire.source_kind ? { sourceKind: wire.source_kind } : {}),
    expiresAtMs: wire.expires_at_ms,
    ...(wire.require_at_anchor ? { requireAtAnchor: true } : {}),
  };
}

export function previewOf(
  wire: z.infer<typeof previewWireSchema>
): ProactiveDraftPreview | null {
  if (wire.lease_only === true) return null;
  const kind = wire.artifact_kind ?? "prd";
  const bodyBytes = Buffer.byteLength(wire.body_markdown, "utf8");
  const variant =
    kind === "prd"
      ? wire.artifact_mime === undefined &&
        wire.image_base64 === undefined &&
        wire.demo_html === undefined &&
        bodyBytes <= PROACTIVE_DRAFT_MAX_BYTES
        ? ({ artifactKind: "prd" } as const)
        : null
      : kind === "image"
        ? wire.demo_html === undefined &&
          bodyBytes <= PROACTIVE_IMAGE_CAPTION_MAX_BYTES &&
          wire.artifact_mime &&
          wire.artifact_mime !== "text/html" &&
          wire.image_base64 &&
          decodeValidatedImage(wire.image_base64, wire.artifact_mime)
          ? ({
              artifactKind: "image",
              artifactMime: wire.artifact_mime,
              imageBase64: wire.image_base64,
            } as const)
          : null
        : wire.image_base64 === undefined &&
            bodyBytes <= PROACTIVE_IMAGE_CAPTION_MAX_BYTES &&
            wire.artifact_mime === "text/html" &&
            wire.demo_html !== undefined &&
            isValidDemoHtml(wire.demo_html)
          ? ({
              artifactKind: "demo",
              artifactMime: "text/html",
              demoHtml: wire.demo_html,
            } as const)
          : null;
  if (!variant) return null;
  return {
    ...variant,
    draftId: wire.draft_id,
    draftRev: wire.draft_rev,
    rowGeneration: wire.row_generation,
    rootKey: wire.root_key,
    mailKey: wire.mail_key,
    intentEpoch: wire.intent_epoch,
    title: wire.title,
    bodyMarkdown: wire.body_markdown,
    evidenceRev: wire.evidence_rev,
    validUntilMs: wire.valid_until_ms,
    expiresAtMs: wire.expires_at_ms,
    snapshotAtMs: wire.snapshot_at_ms,
    staleUnverified: wire.stale_unverified,
    discussionUpdated: wire.discussion_updated,
    contributingSources: wire.contributing_sources.map((source) => ({
      sourceId: source.source_id,
      toolkit: source.toolkit,
      label: source.label,
      url: source.url,
      readStatus: source.read_status,
    })),
  };
}

export interface ProactiveApi {
  anchorTrigger(
    body: AnchorTriggerBody,
    signal: AbortSignal
  ): Promise<ApiResult<TriggerAnswer>>;
  claim(body: ClaimBody, signal: AbortSignal): Promise<ApiResult<TriggerAnswer>>;
  preview(
    workspaceId: string,
    draftId: string,
    signal: AbortSignal,
    expectedDraftRev?: number
  ): Promise<ApiResult<ProactiveDraftPreview>>;
  previewLease(
    workspaceId: string,
    draftId: string,
    expectedDraftRev: number,
    signal: AbortSignal
  ): Promise<ApiResult<ProactiveDraftPreviewLease>>;
  discard(
    workspaceId: string,
    draftId: string,
    draftRev: number,
    signal: AbortSignal
  ): Promise<
    ApiResult<{ rowGeneration: number; burnAtMs: number; undoWindowMs: number }>
  >;
  undoDiscard(
    workspaceId: string,
    draftId: string,
    rowGeneration: number,
    signal: AbortSignal
  ): Promise<ApiResult<null>>;
  applyTask(
    input: {
      workspaceId: string;
      mailKey: string;
      lane: ProactiveLane;
      draftId?: string | undefined;
      draftRev?: number | undefined;
      intentEpoch: string;
      target: ApplyTargetWire;
    },
    signal: AbortSignal
  ): Promise<
    ApiResult<{
      taskId: string;
      conversationId: string;
      groupId?: string;
      recovered: boolean;
    }>
  >;
  applySaveLocalAck(
    input: {
      workspaceId: string;
      mailKey: string;
      draftId: string;
      draftRev: number;
      intentEpoch: string;
      burnAfterSave: boolean;
    },
    signal: AbortSignal
  ): Promise<ApiResult<null>>;
  dismiss(
    input: {
      workspaceId: string;
      mailKey: string;
      intentEpoch: string;
      draftId?: string | undefined;
    },
    signal: AbortSignal
  ): Promise<ApiResult<null>>;
  listActiveDrafts(
    workspaceId: string,
    signal: AbortSignal
  ): Promise<ApiResult<DraftHandle[]>>;
  subscribeEvents?(
    workspaceId: string,
    handlers: {
      onConnected?: () => void;
      onDraftReady: (event: DraftReadyEvent) => void;
    },
    signal: AbortSignal
  ): Promise<ApiResult<null>>;
  streamDraft?(
    params: {
      workspaceId: string;
      draftId: string;
      expectedDraftRev?: number | undefined;
    },
    onChunk: (delta: string) => void,
    signal: AbortSignal
  ): Promise<ApiResult<ProactiveDraftPreview>>;
  steerDraft?(
    params: {
      workspaceId: string;
      draftId: string;
      draftRev: number;
      instruction: string;
      stream?: boolean | undefined;
    },
    onChunk: ((delta: string) => void) | undefined,
    signal: AbortSignal
  ): Promise<ApiResult<ProactiveDraftPreview>>;
  muteScope?(
    params: {
      workspaceId: string;
      scopeKey: string;
      mode: ScopeMuteMode;
      label?: string | undefined;
    },
    signal: AbortSignal
  ): Promise<ApiResult<null>>;
}

const MAX_ANSWER_BYTES = 256 * 1024;
const STRICT_UTF8_DECODER = new TextDecoder("utf-8", { fatal: true });

async function readBoundedText(response: Response, maxBytes: number): Promise<string> {
  const reader = response.body?.getReader();
  if (!reader) {
    if (typeof response.arrayBuffer === "function") {
      const bytes = new Uint8Array(await response.arrayBuffer());
      if (bytes.byteLength > maxBytes) throw new Error("too large");
      return STRICT_UTF8_DECODER.decode(bytes);
    }
    const text = await response.text();
    if (Buffer.byteLength(text, "utf8") > maxBytes) throw new Error("too large");
    return text;
  }
  const chunks: Uint8Array[] = [];
  for (
    let total = 0, next = await reader.read();
    !next.done;
    next = await reader.read()
  ) {
    if ((total += next.value.byteLength) > maxBytes) {
      await reader.cancel().catch(() => undefined);
      throw new Error("too large");
    }
    chunks.push(next.value);
  }
  return STRICT_UTF8_DECODER.decode(Buffer.concat(chunks));
}

const draftPath = (draftId: string, action: string) =>
  `${PROACTIVE_API_PREFIX}/drafts/${encodeURIComponent(draftId)}/${action}`;
const proposalPath = (key: string, action: string) =>
  `${PROACTIVE_API_PREFIX}/proposals/${encodeURIComponent(key)}/${action}`;

export const FILE_DECIDE_PATH = `${PROACTIVE_API_PREFIX}/file-decide`;

export const fileDecideResponseSchema = z.union([
  z.looseObject({
    ok: z.literal(true),
    need_bp: z.number().int().min(0).max(10_000),
    pick: z.string().regex(/^(c[0-7]|none)$/),
    top1_bp: z.number().int().min(0).max(10_000),
    margin_bp: z.number().int().min(-10_000).max(10_000),
  }),
  z.looseObject({
    ok: z.literal(false),
    skipped_reason: z.string().min(1).max(64),
  }),
]);

export function fileDecideBody(
  request: FileDecideRequest,
  workspaceId: string | undefined
) {
  return {
    ...(workspaceId ? { workspace_id: workspaceId } : {}),
    ...(request.anchor
      ? { anchor: { type: request.anchor.type, key: request.anchor.key } }
      : {}),
    input_text: request.input_text,
    app_category: request.app_category,
    local_date: request.local_date,
    candidates: request.candidates.map((candidate) => ({
      id: candidate.id,
      name: candidate.name,
      ext: candidate.ext,
      ...(candidate.age_sec === undefined ? {} : { age_sec: candidate.age_sec }),
      modified_date: candidate.modified_date,
      ...(candidate.opened_date === undefined
        ? {}
        : { opened_date: candidate.opened_date }),
      ...(candidate.front_ago_sec === undefined
        ? {}
        : { front_ago_sec: candidate.front_ago_sec }),
      intent: candidate.intent,
      edge_match: candidate.edge_match,
      ...(candidate.context === undefined ? {} : { context: candidate.context }),
    })),
    // The server takes 1..5000 ms; the client caps at T1_BUDGET_MS (4500 ms).
    remaining_budget_ms: Math.min(
      T1_BUDGET_MS,
      Math.max(1, Math.floor(request.remaining_budget_ms))
    ),
  };
}

interface Transport {
  lease: () => SessionProductLease | undefined;
  send: (request: Request, url: URL) => ReturnType<typeof proxyCommaApiRequest>;
}

export function createSlackResolver(options: Transport) {
  const call = createRequester(options);
  const channel = z.object({ team: z.string(), host: z.string(), channel: z.string() });
  return async (
    workspace_id: string,
    team: string,
    id: string,
    signal: AbortSignal
  ) => {
    const response = await call(
      "POST",
      `${PROACTIVE_API_PREFIX}/slack-channel`,
      { workspace_id, team, channel: id },
      signal,
      (json) => channel.safeParse(json).data ?? null
    );
    if (response.ok) return response.value;
    return response.status === 403 ? ("denied" as const) : null;
  };
}

export function createFileDecideClient(
  options: Transport & { workspaceId: () => string | undefined }
): FileDecidePort {
  const request = createRequester(options);
  return async (input, signal) => {
    try {
      const result = await request(
        "POST",
        FILE_DECIDE_PATH,
        () => fileDecideBody(input, options.workspaceId()),
        signal,
        (json) => fileDecideResponseSchema.safeParse(json).data ?? null
      );
      return result.ok ? result.value : null;
    } catch {
      return null;
    }
  };
}

function failure(errorCode: string, status = 0, noEffect = false) {
  return {
    ok: false as const,
    status,
    errorCode,
    retryable: errorCode === "network",
    noEffect,
  };
}

// Callers own the deadline: F uses the remaining ranking budget, T/R use the auth epoch and request timeout.
function createRequester({ lease, send }: Transport, capabilityHeader?: string) {
  return async function requestJson<T>(
    method: "GET" | "POST" | "PUT",
    path: string,
    body: unknown,
    signal: AbortSignal,
    read: (json: unknown) => T | null,
    maxAnswerBytes = MAX_ANSWER_BYTES,
    readExistingTask = false
  ): Promise<ApiResult<T>> {
    const current = lease();
    if (!current) return failure("signed_out", 0, true);
    if (signal.aborted) return failure("aborted", 0, true);
    const ranking = path === FILE_DECIDE_PATH;
    let response: Response | undefined;
    let json: unknown;
    try {
      response = await send(
        new Request(new URL(path, "https://core.invalid"), {
          method,
          headers: {
            ...(capabilityHeader
              ? {
                  accept: "application/json",
                  [CLIENT_CAPABILITIES_HEADER]: capabilityHeader,
                }
              : {}),
            ...(body === undefined ? {} : { "content-type": "application/json" }),
            [sessionPresenceExpectationHeader]: JSON.stringify({
              authorityInstanceId: current.authorityInstanceId,
              expectedAudience: current.audience,
              expectedSessionId: current.sessionId,
              generation: current.generation,
            }),
          },
          ...(body === undefined
            ? {}
            : { body: JSON.stringify(typeof body === "function" ? body() : body) }),
          // Main's own fetch never caches a draft (the server says `no-store` too).
          ...(ranking ? {} : { cache: "no-store" as const }),
          signal,
        }),
        new URL(path, "assets://.")
      );
      if (ranking && !response.ok) {
        await response.body?.cancel();
        return failure("network", response.status);
      }
      if (ranking) json = await response.json();
      else {
        const text = await readBoundedText(response, maxAnswerBytes);
        json = text === "" ? null : JSON.parse(text);
      }
    } catch {
      if (signal.aborted) return failure("aborted");
      return failure(response?.ok ? "bad_answer" : "network", response?.status);
    }
    if (!response.ok) {
      const error = errorSchema.safeParse(json);
      const existingTask =
        readExistingTask && response.status === 409
          ? alreadyAcceptedTaskSchema.safeParse(json)
          : undefined;
      return {
        ok: false,
        status: response.status,
        errorCode: error.success ? error.data.error : `http_${response.status}`,
        retryable:
          (error.success ? error.data.retryable : undefined) ?? response.status >= 500,
        // The server's own refusal, by its own error: a 4xx without one may be a proxy's after the server answered.
        noEffect: error.success && response.status >= 400 && response.status < 500,
        ...(existingTask?.success
          ? {
              existingTask: {
                taskId: existingTask.data.task_id,
                groupId: existingTask.data.group_id,
                conversationId: existingTask.data.conversation_id,
              },
            }
          : {}),
      };
    }
    const value = read(json);
    return value === null
      ? failure("bad_answer", response.status)
      : { ok: true, value };
  };
}

export function createProactiveApi(
  options: Transport & { clientCapabilities?: string | readonly string[] | undefined }
): ProactiveApi {
  const call = createRequester(
    options,
    mergeClientCapabilities(options.clientCapabilities, PROACTIVE_CLIENT_CAPABILITIES)
  );
  const readTrigger = (json: unknown): TriggerAnswer | null => {
    const { data } = triggerResponseSchema.safeParse(json);
    if (!data) return null;
    const { ok, skipped_reason, lane, root_key, proposal } = data;
    return {
      ok,
      skippedReason: skipped_reason ?? null,
      ...(lane !== undefined ? { lane } : {}),
      ...(root_key !== undefined ? { rootKey: root_key } : {}),
      proposal: ok && proposal ? proposalOf(proposal) : null,
    };
  };
  const readPreview = (json: unknown) => {
    const parsed = previewWireSchema.safeParse(json);
    return parsed.success ? previewOf(parsed.data) : null;
  };
  const capHeader = mergeClientCapabilities(
    options.clientCapabilities,
    PROACTIVE_CLIENT_CAPABILITIES
  );
  const openStream = async (
    method: "GET" | "POST",
    path: string,
    body: unknown,
    accept: string,
    signal: AbortSignal
  ): Promise<
    { ok: true; response: Response } | { ok: false; failure: ApiResult<never> }
  > => {
    const current = options.lease();
    if (!current) return { ok: false, failure: failure("signed_out", 0, true) };
    if (signal.aborted) return { ok: false, failure: failure("aborted", 0, true) };
    let response: Response;
    try {
      response = await options.send(
        new Request(new URL(path, "https://core.invalid"), {
          method,
          headers: {
            accept,
            [CLIENT_CAPABILITIES_HEADER]: capHeader,
            ...(body === undefined ? {} : { "content-type": "application/json" }),
            [sessionPresenceExpectationHeader]: JSON.stringify({
              authorityInstanceId: current.authorityInstanceId,
              expectedAudience: current.audience,
              expectedSessionId: current.sessionId,
              generation: current.generation,
            }),
          },
          ...(body === undefined ? {} : { body: JSON.stringify(body) }),
          cache: "no-store",
          signal,
        }),
        new URL(path, "assets://.")
      );
    } catch {
      return {
        ok: false,
        failure: signal.aborted ? failure("aborted") : failure("network"),
      };
    }
    if (!response.ok) {
      let json: unknown = null;
      try {
        const text = await readBoundedText(response, MAX_ANSWER_BYTES);
        json = text === "" ? null : JSON.parse(text);
      } catch {
        // ignore body parse failure on error status
      }
      const error = errorSchema.safeParse(json);
      return {
        ok: false,
        failure: {
          ok: false,
          status: response.status,
          errorCode: error.success ? error.data.error : `http_${response.status}`,
          retryable:
            (error.success ? error.data.retryable : undefined) ??
            response.status >= 500,
          noEffect: error.success && response.status >= 400 && response.status < 500,
        },
      };
    }
    return { ok: true, response };
  };

  const readSseStream = async (
    response: Response,
    maxBytes: number,
    onFrame: (frame: SseFrame) => boolean | void
  ): Promise<void> => {
    const parser = new SseFrameParser({
      maxFrameBytes: SSE_MAX_FRAME_BYTES,
      maxDoneFrameBytes: maxBytes,
    });
    const decoder = new TextDecoder("utf-8");
    const reader = response.body?.getReader();
    if (!reader) {
      const text = await response.text();
      if (Buffer.byteLength(text, "utf8") > maxBytes)
        throw new SseProtocolError("too large");
      for (const frame of parser.feed(text)) {
        if (onFrame(frame) === true) return;
      }
      for (const frame of parser.flush()) {
        if (onFrame(frame) === true) return;
      }
      return;
    }
    let total = 0;
    let streamDone = false;
    try {
      for (;;) {
        const next = await reader.read();
        if (next.done) {
          streamDone = true;
          break;
        }
        if ((total += next.value.byteLength) > maxBytes) {
          throw new SseProtocolError("too large");
        }
        const chunk = decoder.decode(next.value, { stream: true });
        for (const frame of parser.feed(chunk)) {
          if (onFrame(frame) === true) return;
        }
      }
      const tail = decoder.decode();
      if (tail) {
        for (const frame of parser.feed(tail)) {
          if (onFrame(frame) === true) return;
        }
      }
      for (const frame of parser.flush()) {
        if (onFrame(frame) === true) return;
      }
    } finally {
      if (!streamDone) {
        await reader.cancel().catch(() => undefined);
      }
      reader.releaseLock();
    }
  };

  const readPreviewSse = async (
    response: Response,
    onChunk: ((delta: string) => void) | undefined,
    signal: AbortSignal
  ): Promise<ApiResult<ProactiveDraftPreview>> => {
    let preview: ProactiveDraftPreview | null = null;
    let streamError: ApiResult<ProactiveDraftPreview> | null = null;
    try {
      await readSseStream(response, MAX_PREVIEW_ANSWER_BYTES, (frame) => {
        if (frame.event === "chunk") {
          try {
            const parsed = sseChunkDataSchema.safeParse(JSON.parse(frame.data));
            if (parsed.success) onChunk?.(parsed.data.delta);
          } catch {
            // ignore malformed chunk
          }
        } else if (frame.event === "done") {
          try {
            preview = readPreview(JSON.parse(frame.data));
          } catch {
            preview = null;
          }
          return true;
        } else if (frame.event === "error") {
          let code = "stream_error";
          let retryable = false;
          try {
            const raw = JSON.parse(frame.data) as Record<string, unknown> | null;
            const parsed = errorSchema.safeParse(raw);
            if (parsed.success) {
              code = parsed.data.error;
              retryable = parsed.data.retryable ?? false;
            } else if (raw && typeof raw.error_code === "string" && raw.error_code) {
              code = raw.error_code;
              retryable = raw.retryable === true;
            }
          } catch {
            // fallback to stream_error
          }
          streamError = {
            ok: false,
            status: response.status,
            errorCode: code,
            retryable,
            noEffect: false,
          };
          return true;
        }
        return false;
      });
    } catch (err) {
      if (signal.aborted) return failure("aborted");
      if (err instanceof SseProtocolError)
        return failure("bad_answer", response.status);
      return failure("network", response.status);
    }
    if (preview) return { ok: true, value: preview };
    if (streamError) return streamError;
    return failure("bad_answer", response.status);
  };

  return {
    anchorTrigger: (body, signal) =>
      call(
        "POST",
        `${PROACTIVE_API_PREFIX}/anchor-trigger`,
        anchorTriggerBody(body),
        signal,
        readTrigger
      ),
    claim: (body, signal) =>
      call(
        "POST",
        `${PROACTIVE_API_PREFIX}/proposals/claim`,
        claimBody(body),
        signal,
        readTrigger
      ),
    preview: (workspaceId, draftId, signal, expectedDraftRev) =>
      call(
        "GET",
        `${draftPath(draftId, "preview")}?${new URLSearchParams({
          workspace_id: workspaceId,
          ...(expectedDraftRev === undefined || expectedDraftRev <= 0
            ? {}
            : { expected_draft_rev: String(expectedDraftRev) }),
        })}`,
        undefined,
        signal,
        readPreview,
        MAX_PREVIEW_ANSWER_BYTES
      ),
    previewLease: (workspaceId, draftId, expectedDraftRev, signal) =>
      call(
        "GET",
        `${draftPath(draftId, "preview")}?${new URLSearchParams({ workspace_id: workspaceId, expected_draft_rev: String(expectedDraftRev), lease_only: "1" })}`,
        undefined,
        signal,
        (json) => previewLeaseWireSchema.safeParse(json).data ?? null
      ),
    discard: (workspaceId, draftId, draftRev, signal) =>
      call(
        "POST",
        draftPath(draftId, "discard"),
        { workspace_id: workspaceId, draft_rev: draftRev },
        signal,
        (json) => {
          const parsed = discardSchema.safeParse(json);
          return parsed.success
            ? {
                rowGeneration: parsed.data.row_generation,
                burnAtMs: parsed.data.burn_at_ms,
                undoWindowMs: parsed.data.undo_window_ms,
              }
            : null;
        }
      ),
    undoDiscard: (workspaceId, draftId, rowGeneration, signal) =>
      call(
        "POST",
        draftPath(draftId, "undo-discard"),
        { workspace_id: workspaceId, row_generation: rowGeneration },
        signal,
        readAck
      ).then(noneToNull),
    applyTask: (input, signal) =>
      call(
        "POST",
        proposalPath(input.mailKey, "apply"),
        {
          workspace_id: input.workspaceId,
          lane: input.lane,
          ...(input.draftId === undefined ? {} : { draft_id: input.draftId }),
          ...(input.draftRev === undefined ? {} : { draft_rev: input.draftRev }),
          intent_epoch: input.intentEpoch,
          mode: "task",
          target: input.target,
        },
        signal,
        (json) => {
          const parsed = applyTaskSchema.safeParse(json);
          return parsed.success
            ? {
                taskId: parsed.data.task_id,
                conversationId: parsed.data.conversation_id,
                ...(parsed.data.group_id ? { groupId: parsed.data.group_id } : {}),
                recovered: parsed.data.recovered ?? false,
              }
            : null;
        },
        MAX_ANSWER_BYTES,
        true
      ),
    applySaveLocalAck: (input, signal) =>
      call(
        "POST",
        proposalPath(input.mailKey, "apply"),
        {
          workspace_id: input.workspaceId,
          lane: "R",
          draft_id: input.draftId,
          draft_rev: input.draftRev,
          intent_epoch: input.intentEpoch,
          mode: "save_local_ack",
          burn_after_save: input.burnAfterSave,
        },
        signal,
        readAck
      ).then(noneToNull),
    dismiss: (input, signal) =>
      call(
        "POST",
        proposalPath(input.mailKey, "dismiss"),
        {
          workspace_id: input.workspaceId,
          intent_epoch: input.intentEpoch,
          ...(input.draftId === undefined ? {} : { draft_id: input.draftId }),
        },
        signal,
        readAck
      ).then(noneToNull),
    listActiveDrafts: (workspaceId, signal) =>
      call(
        "GET",
        `${PROACTIVE_API_PREFIX}/drafts?${new URLSearchParams({ workspace_id: workspaceId })}`,
        undefined,
        signal,
        (json) => {
          const parsed = draftHandlesSchema.safeParse(json);
          if (!parsed.success) return null;
          const out: DraftHandle[] = [];
          for (const raw of parsed.data.drafts) {
            const item = draftHandleItemSchema.safeParse(raw);
            if (!item.success) continue;
            out.push({
              draftId: item.data.draft_id,
              draftRev: item.data.draft_rev,
              rootKey: item.data.root_key,
              mailKey: item.data.mail_key,
              title: item.data.title,
              expiresAtMs: item.data.expires_at_ms,
            });
          }
          return out;
        }
      ),
    subscribeEvents: async (workspaceId, handlers, signal) => {
      const opened = await openStream(
        "GET",
        `${PROACTIVE_API_PREFIX}/events?${new URLSearchParams({ workspace_id: workspaceId })}`,
        undefined,
        "text/event-stream",
        signal
      );
      if (!opened.ok) return opened.failure;
      try {
        await readSseStream(opened.response, MAX_PREVIEW_ANSWER_BYTES, (frame) => {
          if (frame.event === "connected") {
            handlers.onConnected?.();
          } else if (frame.event === "draft_ready") {
            const ev = parseDraftReadyEvent(frame.data);
            if (ev) handlers.onDraftReady(ev);
          }
        });
      } catch {
        return signal.aborted
          ? failure("aborted")
          : failure("network", opened.response.status);
      }
      return { ok: true, value: null };
    },
    streamDraft: async (params, onChunk, signal) => {
      const opened = await openStream(
        "GET",
        `${draftPath(params.draftId, "stream")}?${new URLSearchParams({
          workspace_id: params.workspaceId,
          ...(params.expectedDraftRev === undefined || params.expectedDraftRev <= 0
            ? {}
            : { expected_draft_rev: String(params.expectedDraftRev) }),
        })}`,
        undefined,
        "text/event-stream",
        signal
      );
      if (!opened.ok) return opened.failure;
      return readPreviewSse(opened.response, onChunk, signal);
    },
    steerDraft: async (params, onChunk, signal) => {
      const body = {
        workspace_id: params.workspaceId,
        draft_rev: params.draftRev,
        instruction: params.instruction,
        ...(params.stream ? { stream: true } : {}),
      };
      if (params.stream) {
        const opened = await openStream(
          "POST",
          draftPath(params.draftId, "steer"),
          body,
          "text/event-stream, application/json",
          signal
        );
        if (!opened.ok) return opened.failure;
        const ct = opened.response.headers.get("content-type") ?? "";
        if (ct.includes("text/event-stream")) {
          return readPreviewSse(opened.response, onChunk, signal);
        }
        try {
          const text = await readBoundedText(opened.response, MAX_PREVIEW_ANSWER_BYTES);
          const preview = readPreview(text === "" ? null : JSON.parse(text));
          return preview
            ? { ok: true, value: preview }
            : failure("bad_answer", opened.response.status);
        } catch {
          return signal.aborted
            ? failure("aborted")
            : failure("bad_answer", opened.response.status);
        }
      }
      return call(
        "POST",
        draftPath(params.draftId, "steer"),
        body,
        signal,
        readPreview,
        MAX_PREVIEW_ANSWER_BYTES
      );
    },
    muteScope: (params, signal) =>
      call(
        "POST",
        `${PROACTIVE_API_PREFIX}/scopes/mute`,
        {
          workspace_id: params.workspaceId,
          scope_key: params.scopeKey,
          mode: params.mode,
          ...(params.label ? { label: params.label } : {}),
        },
        signal,
        readAck
      ).then(noneToNull),
  };
}

const NONE = Symbol("none");
const readAck = (json: unknown): typeof NONE | null =>
  okSchema.safeParse(json).success ? NONE : null;
function noneToNull(result: ApiResult<typeof NONE>): ApiResult<null> {
  return result.ok ? { ok: true, value: null } : result;
}
