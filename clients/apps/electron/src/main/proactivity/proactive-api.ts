// Lanes T and R's calls to `/v1/comma/proactive/...` (pr2-contracts §3 and §5; the local CLI switches and
// confirmations are this computer's station's alone, tr-orchestrator.ts), through Main's `/v1` proxy with the signed-in
// session's credential and its presence fence, like lane F's one call. Bodies are built field by field from closed
// types (the server refuses unknown keys); answers are read strictly. Every failure is a result, never a throw: the
// network, an abort (a moved authorization epoch), a timeout and a refusal each have their code.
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

/**
 * A call's answer. A failure says whether the call certainly had no effect (`noEffect`): only when it returned before
 * the request was handed to the transport (signed out, already aborted), or when the server itself refused it with a
 * 4xx naming its own error. Any other failure may have taken effect: the transport threw or was aborted after sending,
 * the answer could not be read, a 4xx or 5xx without the server's own error (a proxy's, such as Main's own 409 when its
 * credential is gone after the server answered), any 5xx.
 */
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

const proposalWireSchema = z
  .object({
    key: z.string().min(1).max(256),
    lane: z.enum(["R", "T"]),
    root_key: z.string().min(1).max(160),
    intent_epoch: z.string().min(1).max(128),
    draft_id: z.string().min(1).max(256).nullable().optional(),
    draft_rev: z.number().int().positive().nullable().optional(),
    title: z.string().min(1).max(160),
    /** Its root anchor's type: the row's own words are the client's (proposal-labels.ts). */
    source_kind: z.enum(ANCHOR_TYPES).optional(),
    source_url: z.string().max(2_048).nullable().optional(),
    evidence_rev: z.string().max(128).optional(),
    runs_on_default: z.enum(["sandbox", "station"]).optional(),
    expires_at_ms: z.number().int().nonnegative(),
    arrived_at_ms: z.number().int().nonnegative().optional(),
    require_at_anchor: z.boolean().optional(),
  })
  .passthrough();

/** A proposal as the server sends it (pr2-contracts §3.1). */
export interface ProposalWire {
  key: string;
  lane: ProactiveLane;
  rootKey: string;
  intentEpoch: string;
  draftId: string | null;
  draftRev: number | null;
  title: string;
  /** Its root anchor's type, when the server says it (else the anchor it came for). */
  sourceKind?: AnchorType;
  expiresAtMs: number;
  /** An R draft that fell back to T: it too is shown only while its anchor is in front. */
  requireAtAnchor?: boolean;
}

const triggerResponseSchema = z
  .object({
    ok: z.boolean(),
    skipped_reason: z.string().max(64).nullable().optional(),
    proposal: proposalWireSchema.nullable().optional(),
  })
  .passthrough();

export interface TriggerAnswer {
  ok: boolean;
  skippedReason: string | null;
  proposal: ProposalWire | null;
}

const previewWireSchema = z
  .object({
    draft_id: z.string().min(1).max(256),
    draft_rev: z.number().int().positive(),
    row_generation: z.number().int().positive(),
    root_key: z.string().min(1).max(160),
    mail_key: z.string().min(1).max(256),
    intent_epoch: z.string().min(1).max(128),
    title: z.string().max(160),
    body_markdown: z.string(),
    artifact_kind: z.enum(["prd", "image", "demo"]).optional(),
    artifact_mime: z
      .union([proactiveImageMimeSchema, z.literal("text/html")])
      .optional(),
    image_base64: z.string().optional(),
    demo_html: z.string().optional(),
    lease_only: z.boolean().optional(),
    evidence_rev: z.string().max(128),
    valid_until_ms: z.number().int().nonnegative(),
    expires_at_ms: z.number().int().nonnegative(),
    snapshot_at_ms: z.number().int().nonnegative(),
    stale_unverified: z.boolean(),
    discussion_updated: z.boolean(),
    contributing_sources: z
      .array(
        z
          .object({
            source_id: z.string().max(256),
            toolkit: z.string().max(128),
            label: z.string().max(256),
            url: z.string().max(2_048),
            read_status: z.enum(["verified", "unread"]),
          })
          .passthrough()
      )
      .max(16),
  })
  .passthrough();

export const previewLeaseWireSchema = z
  .object({
    lease_only: z.literal(true),
    draft_id: z.string().min(1).max(256),
    draft_rev: z.number().int().positive(),
    row_generation: z.number().int().positive(),
    valid_until_ms: z.number().int().nonnegative(),
    expires_at_ms: z.number().int().nonnegative(),
    stale_unverified: z.boolean(),
    discussion_updated: z.boolean(),
  })
  .passthrough()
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

const errorSchema = z
  .object({ error: z.string().max(64), retryable: z.boolean().optional() })
  .passthrough();

const existingTaskIdSchema = z
  .string()
  .min(1)
  .max(256)
  .regex(/^[A-Za-z0-9._:-]+$/u)
  .refine((value) => value !== "." && value !== "..");
const alreadyAcceptedTaskSchema = z
  .object({
    error: z.literal("already_accepted"),
    task_id: existingTaskIdSchema,
    group_id: existingTaskIdSchema,
    conversation_id: existingTaskIdSchema,
  })
  .passthrough();

const discardSchema = z
  .object({
    ok: z.literal(true),
    row_generation: z.number().int().positive(),
    burn_at_ms: z.number().int().nonnegative(),
    undo_window_ms: z.number().int().nonnegative(),
  })
  .passthrough();
const undoSchema = z.object({ ok: z.literal(true) }).passthrough();
const applyTaskSchema = z
  .object({
    ok: z.literal(true),
    task_id: z.string().max(256),
    conversation_id: z.string().max(256),
    /** The Task's group, to open it in Comma (a server from before does not say). */
    group_id: z.string().min(1).max(256).optional(),
    recovered: z.boolean().optional(),
  })
  .passthrough();
const applySaveSchema = z.object({ ok: z.literal(true) }).passthrough();
const okSchema = z.object({ ok: z.literal(true) }).passthrough();
const draftHandlesSchema = z
  .object({
    drafts: z
      .array(
        z
          .object({
            draft_id: z.string().min(1).max(256),
            draft_rev: z.number().int().positive(),
            root_key: z.string().min(1).max(160),
            mail_key: z.string().min(1).max(256),
            title: z.string().max(160),
            expires_at_ms: z.number().int().nonnegative(),
          })
          .passthrough()
      )
      .max(64),
  })
  .passthrough();

/** An active draft of the owner's, without its text (pr2-contracts §5.2.3). */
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
  /** The owner's active drafts, as handles (no text), to open one whose row is not up. */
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

export function createProactiveApi({
  lease,
  send,
  clientCapabilities,
}: {
  /** The signed-in session's lease, or undefined while signed out (no call is made). */
  lease: () => SessionProductLease | undefined;
  /** `proxyCommaApiRequest` bound to Main's credential authority. */
  send: (request: Request, url: URL) => ReturnType<typeof proxyCommaApiRequest>;
  clientCapabilities?: string | readonly string[] | undefined;
}): ProactiveApi {
  const capabilityHeader = mergeClientCapabilities(
    clientCapabilities,
    PROACTIVE_CLIENT_CAPABILITIES
  );
  async function call<T>(
    method: "GET" | "POST" | "PUT",
    path: string,
    body: unknown,
    signal: AbortSignal,
    read: (json: unknown) => T | null,
    maxAnswerBytes = MAX_ANSWER_BYTES,
    readExistingTask = false
  ): Promise<ApiResult<T>> {
    const current = lease();
    if (!current)
      return {
        ok: false,
        status: 0,
        errorCode: "signed_out",
        retryable: false,
        noEffect: true,
      };
    if (signal.aborted)
      return {
        ok: false,
        status: 0,
        errorCode: "aborted",
        retryable: false,
        noEffect: true,
      };
    let response: Response;
    try {
      response = await send(
        new Request(new URL(path, "https://core.invalid"), {
          method,
          headers: {
            accept: "application/json",
            [CLIENT_CAPABILITIES_HEADER]: capabilityHeader,
            ...(body === undefined ? {} : { "content-type": "application/json" }),
            [sessionPresenceExpectationHeader]: JSON.stringify({
              authorityInstanceId: current.authorityInstanceId,
              expectedAudience: current.audience,
              expectedSessionId: current.sessionId,
              generation: current.generation,
            }),
          },
          ...(body === undefined ? {} : { body: JSON.stringify(body) }),
          // Main's own fetch never caches a draft (the server says `no-store` too).
          cache: "no-store",
          signal,
        }),
        new URL(path, "assets://.")
      );
    } catch {
      return signal.aborted
        ? {
            ok: false,
            status: 0,
            errorCode: "aborted",
            retryable: false,
            noEffect: false,
          }
        : {
            ok: false,
            status: 0,
            errorCode: "network",
            retryable: true,
            noEffect: false,
          };
    }
    let json: unknown;
    try {
      const text = await readBoundedText(response, maxAnswerBytes);
      json = text === "" ? null : JSON.parse(text);
    } catch {
      return signal.aborted
        ? {
            ok: false,
            status: 0,
            errorCode: "aborted",
            retryable: false,
            noEffect: false,
          }
        : {
            ok: false,
            status: response.status,
            errorCode: response.ok ? "bad_answer" : "network",
            retryable: !response.ok,
            noEffect: false,
          };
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
      ? {
          ok: false,
          status: response.status,
          errorCode: "bad_answer",
          retryable: false,
          noEffect: false,
        }
      : { ok: true, value };
  }

  const readTrigger = (json: unknown): TriggerAnswer | null => {
    const parsed = triggerResponseSchema.safeParse(json);
    if (!parsed.success) return null;
    return {
      ok: parsed.data.ok,
      skippedReason: parsed.data.skipped_reason ?? null,
      proposal:
        parsed.data.ok && parsed.data.proposal
          ? proposalOf(parsed.data.proposal)
          : null,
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
        (json) => (undoSchema.safeParse(json).success ? NONE : null)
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
        (json) => (applySaveSchema.safeParse(json).success ? NONE : null)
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
        (json) => (okSchema.safeParse(json).success ? NONE : null)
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

/** A successful answer with nothing to read (a `null` read would be taken for a malformed answer). */
const NONE = Symbol("none");
function noneToNull(result: ApiResult<typeof NONE>): ApiResult<null> {
  return result.ok ? { ok: true, value: null } : result;
}
