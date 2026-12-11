// Lane F's one cloud call (REQ-F-05): `POST /v1/comma/proactive/file-decide` through Main's `/v1` proxy, which adds
// the signed-in session's credential and refuses a session that is no longer current. Only the whitelisted request
// fields are sent (`FileDecideRequest`); the answer is read strictly, and any failure is "no answer" (the engine
// abstains silently).
import {
  sessionPresenceExpectationHeader,
  type SessionProductLease,
} from "@comma/session-contract";
import { z } from "zod";

import type { FileDecidePort, FileDecideRequest } from "./lane-f-engine";
import type { proxyCommaApiRequest } from "../protocol";

export const FILE_DECIDE_PATH = "/v1/comma/proactive/file-decide";

export const fileDecideResponseSchema = z
  .object({
    // A skipped ranking answers `ok: false` with a `skipped_reason`; it fails this schema and is dropped silently.
    ok: z.literal(true),
    need_bp: z.number().int().min(0).max(10_000),
    pick: z.string().regex(/^(c[0-7]|none)$/),
    top1_bp: z.number().int().min(0).max(10_000),
    margin_bp: z.number().int().min(-10_000).max(10_000),
  })
  .passthrough();

/** Copies only the fields the server's schema accepts, so nothing else can ride along. */
export function fileDecideBody(
  request: FileDecideRequest,
  workspaceId: string | undefined
) {
  return {
    ...(workspaceId ? { workspace_id: workspaceId } : {}),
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
    })),
    // The server takes 1..500 ms.
    remaining_budget_ms: Math.min(
      500,
      Math.max(1, Math.floor(request.remaining_budget_ms))
    ),
  };
}

export function createFileDecideClient({
  lease,
  workspaceId,
  send,
}: {
  /** The signed-in session's lease, or undefined while signed out (no call is made). */
  lease: () => SessionProductLease | undefined;
  /** The current workspace, whose Router context the server meters the call in. */
  workspaceId: () => string | undefined;
  /** `proxyCommaApiRequest` bound to Main's credential authority. */
  send: (request: Request, url: URL) => ReturnType<typeof proxyCommaApiRequest>;
}): FileDecidePort {
  return async (request, signal) => {
    const current = lease();
    if (!current) return null;
    try {
      const response = await send(
        new Request(new URL(FILE_DECIDE_PATH, "https://core.invalid"), {
          method: "POST",
          headers: {
            "content-type": "application/json",
            [sessionPresenceExpectationHeader]: JSON.stringify({
              authorityInstanceId: current.authorityInstanceId,
              expectedAudience: current.audience,
              expectedSessionId: current.sessionId,
              generation: current.generation,
            }),
          },
          body: JSON.stringify(fileDecideBody(request, workspaceId())),
          signal,
        }),
        new URL(FILE_DECIDE_PATH, "assets://.")
      );
      if (!response.ok) {
        await response.body?.cancel();
        return null;
      }
      const parsed = fileDecideResponseSchema.safeParse(await response.json());
      return parsed.success ? parsed.data : null;
    } catch {
      return null;
    }
  };
}
