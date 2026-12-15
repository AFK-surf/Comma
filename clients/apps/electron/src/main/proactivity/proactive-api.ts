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
  type AnchorTriggerBody,
  type AnchorType,
  type ClaimBody,
} from "./anchor-trigger";

export const PROACTIVE_API_PREFIX = "/v1/comma/proactive";
export const CLIENT_CAPABILITIES_HEADER = "x-comma-client-capabilities";
export const PROACTIVE_IMAGE_CAPABILITY = "proactive-image";
export const PROACTIVE_DEMO_CAPABILITY = "proactive-demo";
export const MAX_PREVIEW_ANSWER_BYTES = 3_355_443;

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
  draft_rev: z.number().int().positive().nullable().optional(),
  title: z.string().min(1).max(160),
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
  title: z.string().max(160),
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
const draftHandlesSchema = z.looseObject({
  drafts: z
    .array(
      z.looseObject({
        draft_id: z.string().min(1).max(256),
        draft_rev: z.number().int().positive(),
        root_key: z.string().min(1).max(160),
        mail_key: z.string().min(1).max(256),
        title: z.string().max(160),
        expires_at_ms: z.number().int().nonnegative(),
      })
    )
    .max(64),
});

export interface DraftHandle {
  draftId: string;
  draftRev: number;
  rootKey: string;
  mailKey: string;
  title: string;
  expiresAtMs: number;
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
  return {
    key: wire.key,
    lane: wire.lane,
    rootKey: wire.root_key,
    intentEpoch: wire.intent_epoch,
    draftId: wire.draft_id ?? null,
    draftRev: wire.draft_rev ?? null,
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
          ...(expectedDraftRev === undefined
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
          return parsed.success
            ? parsed.data.drafts.map((draft) => ({
                draftId: draft.draft_id,
                draftRev: draft.draft_rev,
                rootKey: draft.root_key,
                mailKey: draft.mail_key,
                title: draft.title,
                expiresAtMs: draft.expires_at_ms,
              }))
            : null;
        }
      ),
  };
}

const NONE = Symbol("none");
const readAck = (json: unknown): typeof NONE | null =>
  okSchema.safeParse(json).success ? NONE : null;
function noneToNull(result: ApiResult<typeof NONE>): ApiResult<null> {
  return result.ok ? { ok: true, value: null } : result;
}
