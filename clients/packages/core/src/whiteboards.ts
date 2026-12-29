// Comma Whiteboard HTTP calls (`whiteboard.*`), running on the client core's Effect fibers.
// One board per Task (`whiteboard-contract.md` v4): GET/PUT with strict ETag CAS, attachment pinning,
// group file upload/read, and cancellable Task-scoped image operations (`remove_bg` / `upscale`).
import { CoreError, fromUtf8, utf8 } from "@comma/core-kernel";
import { Effect } from "effect";
import { z } from "zod";
import { REQUEST_TIMEOUT_MS, route } from "./api.ts";
import type {
  WhiteboardCoreGetResult,
  WhiteboardCorePutResult,
  WhiteboardImageOpResult,
  WhiteboardRealtimeTicketResult,
} from "./contract.ts";
import type { Ctx } from "./ctx.ts";
import { header } from "./host.ts";

/** Remove BG and Upscale run hosted media pipelines and can take longer than standard 30s RPCs. */
const IMAGE_OP_TIMEOUT_MS = 120_000;

const nonEmptyString = z.string().min(1);

const scopeSchema = z.enum(["workspace", "collaborator"]).optional();

const getSchema = z.object({
  groupId: nonEmptyString,
  boardId: nonEmptyString,
  scope: scopeSchema,
  taskId: nonEmptyString.optional(),
});

const putSchema = z.object({
  groupId: nonEmptyString,
  boardId: nonEmptyString,
  board: z.unknown(),
  ifMatch: z.string(),
  connId: z.string().optional(),
  scope: scopeSchema,
  taskId: nonEmptyString.optional(),
});

const realtimeTicketSchema = z.object({
  groupId: nonEmptyString,
  boardId: nonEmptyString,
  scope: scopeSchema,
  taskId: nonEmptyString.optional(),
});

const realtimeTicketResponseSchema = z
  .object({
    ticket: nonEmptyString,
    ws_url: nonEmptyString,
    conn_id: nonEmptyString,
    server_now_ms: z.number(),
    actor: z
      .object({
        user_id: nonEmptyString,
        display_name: z
          .string()
          .nullable()
          .optional()
          .transform((v) => v ?? ""),
        avatar_url: z.string().nullable().optional(),
        color_index: z.number().int().nonnegative().optional(),
        role: z.string(),
        is_guest: z.boolean(),
        can_write: z.boolean(),
      })
      .strip(),
  })
  .strip();

const pinAttachmentSchema = z.object({
  groupId: nonEmptyString,
  conversationId: nonEmptyString,
  messageId: nonEmptyString,
  attachmentIndex: z.number().int().nonnegative(),
  scope: scopeSchema,
  taskId: nonEmptyString.optional(),
});

const uploadFileSchema = z.object({
  groupId: nonEmptyString,
  fileName: nonEmptyString,
  bytes: z.instanceof(Uint8Array),
  mimeType: z.string().optional(),
  scope: scopeSchema,
  taskId: nonEmptyString.optional(),
});

const transcodeImageSchema = z.object({
  bytes: z.instanceof(Uint8Array),
  name: z.string().min(1).max(256),
  mediaType: z.string().max(128),
});

const exportVideoSchema = z.object({
  workspaceId: nonEmptyString,
  boardId: nonEmptyString,
  groupId: nonEmptyString.optional(),
  scope: scopeSchema,
  task_conversation_id: nonEmptyString,
  source_file_path: nonEmptyString,
  source_title: z.string().optional(),
  trim_start_ms: z.number().int().nonnegative(),
  trim_end_ms: z.number().int().positive(),
  muted: z.boolean(),
  playback_rate: z.number().positive(),
  format: z.literal("mp4").optional(),
});

const exportVideoResponseSchema = z
  .object({
    file_path: nonEmptyString,
    mime_type: z.string().optional(),
    name: z.string().optional(),
    size: z.number(),
    duration_ms: z.number(),
  })
  .strip();

const normalizeMediaSchema = z.object({
  workspaceId: nonEmptyString,
  boardId: nonEmptyString,
  groupId: nonEmptyString.optional(),
  scope: scopeSchema,
  taskConversationId: nonEmptyString,
  fileName: nonEmptyString,
  bytes: z.instanceof(Uint8Array),
  mimeType: nonEmptyString,
});

const normalizeMediaResponseSchema = z
  .object({
    file_path: nonEmptyString,
    mime_type: nonEmptyString,
    name: z.string().optional(),
    size: z.number(),
    natural_w: z.number(),
    natural_h: z.number(),
  })
  .strip();

const readFileSchema = z.object({
  groupId: nonEmptyString,
  filePath: z.string(),
  scope: scopeSchema,
  taskId: nonEmptyString.optional(),
});

const runImageOpSchema = z
  .object({
    workspaceId: nonEmptyString,
    boardId: nonEmptyString,
    groupId: nonEmptyString.optional(),
    scope: scopeSchema,
    client_request_id: nonEmptyString,
    task_conversation_id: nonEmptyString,
    action: z.enum(["remove_bg", "upscale", "quick_edit", "split_layers"]),
    source_node_id: nonEmptyString,
    source_file_path: nonEmptyString,
    source_title: z.string(),
    node_id: z.string().min(1).max(128).optional(),
    prompt: z.string().max(8000).optional(),
  })
  .refine(
    (data) =>
      data.action !== "quick_edit" ||
      (typeof data.prompt === "string" && data.prompt.trim().length > 0),
    { message: "prompt is required for quick_edit" }
  );

const pinnedFileSchema = z
  .object({
    path: nonEmptyString,
    name: z.string(),
    size: z.number(),
  })
  .strip();

const imageOpLayerSchema = z
  .object({
    label: z.string().optional(),
    file_path: nonEmptyString,
    mime_type: z.string(),
    name: z.string().optional(),
    size: z.number().optional(),
    natural_w: z.number().int().positive().optional(),
    natural_h: z.number().int().positive().optional(),
  })
  .strip();

const imageOpResponseSchema = z
  .object({
    file_path: nonEmptyString,
    mime_type: z.string().optional(),
    name: z.string().optional(),
    size: z.number().optional(),
    natural_w: z.number().int().positive().optional(),
    natural_h: z.number().int().positive().optional(),
    action: z.enum(["remove_bg", "upscale", "quick_edit", "split_layers"]).optional(),
    source_node_id: z.string().optional(),
    task_conversation_id: z.string().optional(),
    layers: z.array(imageOpLayerSchema).optional(),
  })
  .strip();

function stripEtagQuotes(etag: string | undefined): string {
  if (!etag) return "";
  return etag.replace(/^W\//, "").replace(/^"+|"+$/g, "");
}

function parseJsonObject(body: Uint8Array): Record<string, unknown> | null {
  const text = fromUtf8(body);
  if (!text) return null;
  try {
    const parsed = JSON.parse(text);
    return typeof parsed === "object" && parsed !== null
      ? (parsed as Record<string, unknown>)
      : null;
  } catch {
    return null;
  }
}

function toCoreErrorResult(err: CoreError): {
  kind: "error";
  status?: number;
  message: string;
} {
  return {
    kind: "error",
    ...(err.status !== undefined ? { status: err.status } : {}),
    message: err.message,
  };
}

function extractUploadName(filePath: string): string | null {
  const trimmed = filePath.trim();
  const match = /^\/?uploads\/([^/?#]+)$/.exec(trimmed);
  return match?.[1] ?? null;
}

function resolveBoardRoute(
  groupId: string,
  boardId: string,
  scope?: "workspace" | "collaborator",
  taskId?: string
): string {
  if (scope === "collaborator") {
    const resolvedTaskId = taskId || boardId;
    return route`/v1/comma/collaborations/${groupId}/${resolvedTaskId}/whiteboard`;
  }
  return route`/v1/comma/groups/${groupId}/whiteboards/${boardId}`;
}

export function registerWhiteboards(ctx: Ctx): void {
  ctx.kernel.calls({
    "whiteboard.get": {
      cancellable: true,
      run: (p) => {
        const parsed = getSchema.safeParse(p);
        if (!parsed.success)
          throw CoreError.invalid("groupId and boardId are required");
        const { groupId, boardId, scope, taskId } = parsed.data;
        const boardPath = resolveBoardRoute(groupId, boardId, scope, taskId);
        return ctx.session.account().pipe(
          Effect.flatMap((account) =>
            ctx.api.raw(account, "GET", boardPath, {
              headers: [["accept", "application/json"]],
              anyStatus: true,
            })
          ),
          Effect.map((response): WhiteboardCoreGetResult => {
            if (response.status === 404) return { kind: "not_found" };
            if (response.status < 200 || response.status >= 300) {
              return {
                kind: "error",
                status: response.status,
                message: `HTTP ${response.status}`,
              };
            }
            const data = parseJsonObject(response.body);
            if (!data) {
              return {
                kind: "error",
                status: response.status,
                message: "Invalid board response",
              };
            }
            const revision =
              (typeof data.revision === "string" && data.revision) ||
              stripEtagQuotes(header(response, "etag")) ||
              "";
            if (!revision) {
              return {
                kind: "error",
                status: response.status,
                message: "Missing revision header",
              };
            }
            return { kind: "ok", board: data.board, revision };
          }),
          Effect.catch((err: CoreError) => Effect.succeed(toCoreErrorResult(err)))
        );
      },
    },
    "whiteboard.put": {
      doing: true,
      run: (p) => {
        const parsed = putSchema.safeParse(p);
        if (!parsed.success)
          throw CoreError.invalid("groupId, boardId, and ifMatch are required");
        const { groupId, boardId, board, ifMatch, connId, scope, taskId } = parsed.data;
        const trimmedRev = ifMatch.trim();
        if (!trimmedRev) {
          return Effect.succeed({
            kind: "error" as const,
            status: 428,
            message: "Missing If-Match revision",
          });
        }
        const boardPath = resolveBoardRoute(groupId, boardId, scope, taskId);
        const headers: [string, string][] = [
          ["accept", "application/json"],
          ["content-type", "application/json"],
          ["if-match", `"${trimmedRev}"`],
        ];
        if (connId?.trim()) {
          headers.push(["x-whiteboard-conn-id", connId.trim()]);
        }
        return ctx.session.account().pipe(
          Effect.flatMap((account) =>
            ctx.api.raw(account, "PUT", boardPath, {
              headers,
              body: utf8(JSON.stringify({ board })),
              anyStatus: true,
            })
          ),
          Effect.map((response): WhiteboardCorePutResult => {
            if (response.status === 412) {
              const conflict = parseJsonObject(response.body);
              const remoteRev =
                (typeof conflict?.revision === "string" && conflict.revision) ||
                stripEtagQuotes(header(response, "etag")) ||
                "";
              return {
                kind: "conflict",
                board: conflict?.board,
                revision: remoteRev,
              };
            }
            if (response.status >= 200 && response.status < 300) {
              const data = parseJsonObject(response.body);
              const newRev =
                (typeof data?.revision === "string" && data.revision) ||
                stripEtagQuotes(header(response, "etag")) ||
                trimmedRev;
              return {
                kind: "ok",
                board: data?.board !== undefined ? data.board : board,
                revision: newRev,
              };
            }
            return {
              kind: "error",
              status: response.status,
              message: `HTTP ${response.status}`,
            };
          }),
          Effect.catch((err: CoreError) => Effect.succeed(toCoreErrorResult(err)))
        );
      },
    },
    "whiteboard.realtimeTicket": {
      cancellable: true,
      run: (p) => {
        const parsed = realtimeTicketSchema.safeParse(p);
        if (!parsed.success)
          throw CoreError.invalid("groupId and boardId are required");
        const { groupId, boardId, scope, taskId } = parsed.data;
        const ticketPath = `${resolveBoardRoute(groupId, boardId, scope, taskId)}/realtime-ticket`;
        return ctx.session.account().pipe(
          Effect.flatMap((account) =>
            ctx.api.raw(account, "POST", ticketPath, {
              headers: [
                ["accept", "application/json"],
                ["content-type", "application/json"],
              ],
              body: utf8("{}"),
              anyStatus: true,
            })
          ),
          Effect.map((response): WhiteboardRealtimeTicketResult => {
            if (response.status < 200 || response.status >= 300) {
              return {
                kind: "error",
                status: response.status,
                message: `HTTP ${response.status}`,
              };
            }
            const data = parseJsonObject(response.body);
            const checked = realtimeTicketResponseSchema.safeParse(data);
            if (!checked.success) {
              return {
                kind: "error",
                status: response.status,
                message: "Invalid realtime ticket response",
                nonRetryable: true,
              };
            }
            return {
              kind: "ok",
              ticket: {
                ticket: checked.data.ticket,
                ws_url: checked.data.ws_url,
                conn_id: checked.data.conn_id,
                server_now_ms: checked.data.server_now_ms,
                actor: {
                  user_id: checked.data.actor.user_id,
                  display_name: checked.data.actor.display_name,
                  ...(checked.data.actor.avatar_url !== undefined
                    ? { avatar_url: checked.data.actor.avatar_url }
                    : {}),
                  ...(checked.data.actor.color_index !== undefined
                    ? { color_index: checked.data.actor.color_index }
                    : {}),
                  role: checked.data.actor.role,
                  is_guest: checked.data.actor.is_guest,
                  can_write: checked.data.actor.can_write,
                },
              },
            };
          }),
          Effect.catch((err: CoreError) => Effect.succeed(toCoreErrorResult(err)))
        );
      },
    },
    "whiteboard.pinAttachment": {
      doing: true,
      run: (p) => {
        const parsed = pinAttachmentSchema.safeParse(p);
        if (!parsed.success)
          throw CoreError.invalid("valid attachment target is required");
        const { groupId, conversationId, messageId, attachmentIndex, scope, taskId } =
          parsed.data;
        const isCollab = scope === "collaborator";
        const resolvedTaskId = taskId || conversationId;
        const path = isCollab
          ? route`/v1/comma/collaborations/${groupId}/${resolvedTaskId}/whiteboard/pin-attachment`
          : route`/v1/comma/groups/${groupId}/conversations/${conversationId}/messages/${messageId}/attachments/${String(attachmentIndex)}/workspace-file`;
        const body = isCollab
          ? {
              conversation_id: conversationId,
              message_id: messageId,
              attachment_index: attachmentIndex,
            }
          : {};
        return ctx.session
          .account()
          .pipe(
            Effect.flatMap((account) =>
              ctx.api.request(account, "POST", path, pinnedFileSchema, body)
            )
          );
      },
    },
    "whiteboard.uploadFile": {
      doing: true,
      run: (p) => {
        const parsed = uploadFileSchema.safeParse(p);
        if (!parsed.success)
          throw CoreError.invalid("groupId, fileName, and bytes are required");
        const { groupId, fileName, bytes, mimeType, scope, taskId } = parsed.data;
        const path =
          scope === "collaborator" && taskId
            ? route`/v1/comma/collaborations/${groupId}/${taskId}/whiteboard/uploads`
            : route`/v1/comma/groups/${groupId}/files`;
        const timeoutMs =
          REQUEST_TIMEOUT_MS + Math.ceil(bytes.byteLength / 32_768) * 1_000;
        return ctx.session.account().pipe(
          Effect.flatMap((account) =>
            ctx.api.upload(
              account,
              "POST",
              path,
              pinnedFileSchema,
              {
                field: "file",
                name: fileName,
                type: mimeType || "application/octet-stream",
                bytes,
              },
              timeoutMs
            )
          )
        );
      },
    },
    "whiteboard.uploadFileStream": {
      doing: true,
      run: (p) => {
        const parsed = uploadFileSchema.safeParse(p);
        if (!parsed.success)
          throw CoreError.invalid("groupId, fileName, and bytes are required");
        const { groupId, fileName, bytes, mimeType, scope, taskId } = parsed.data;
        const timeoutMs =
          REQUEST_TIMEOUT_MS + Math.ceil(bytes.byteLength / 32_768) * 1_000;
        if (scope === "collaborator" && taskId) {
          return ctx.session.account().pipe(
            Effect.flatMap((account) =>
              ctx.api.upload(
                account,
                "POST",
                route`/v1/comma/collaborations/${groupId}/${taskId}/whiteboard/uploads`,
                pinnedFileSchema,
                {
                  field: "file",
                  name: fileName,
                  type: mimeType || "application/octet-stream",
                  bytes,
                },
                timeoutMs
              )
            )
          );
        }
        const query = new URLSearchParams({
          name: fileName,
          size: String(bytes.byteLength),
        }).toString();
        return ctx.session.account().pipe(
          Effect.flatMap((account) =>
            ctx.api.raw(
              account,
              "PUT",
              `${route`/v1/comma/groups/${groupId}/files`}?${query}`,
              {
                headers: [
                  ["accept", "application/json"],
                  ["content-type", "application/octet-stream"],
                ],
                body: bytes,
                timeoutMs,
              }
            )
          ),
          Effect.map((response) => {
            const data = parseJsonObject(response.body);
            const checked = pinnedFileSchema.safeParse(data);
            if (!checked.success) {
              throw new CoreError("server", "Invalid stream upload response");
            }
            return checked.data;
          })
        );
      },
    },
    "whiteboard.transcodeImage": {
      cancellable: true,
      run: (p) => {
        const parsed = transcodeImageSchema.safeParse(p);
        if (!parsed.success)
          throw CoreError.invalid("bytes, name, and mediaType are required");
        const transcode = ctx.host.transcodeImage;
        if (!transcode) {
          return Effect.fail(
            new CoreError("unsupported", "Image transcoding is unavailable.")
          );
        }
        return transcode(parsed.data).pipe(
          Effect.mapError((err) => CoreError.host(err))
        );
      },
    },
    "whiteboard.exportVideo": {
      cancellable: true,
      doing: true,
      run: (p) => {
        const parsed = exportVideoSchema.safeParse(p);
        if (!parsed.success)
          throw CoreError.invalid("valid video export params are required");
        const { workspaceId, boardId, groupId, scope, ...body } = parsed.data;
        const path =
          scope === "collaborator" && groupId
            ? route`/v1/comma/collaborations/${groupId}/${body.task_conversation_id}/whiteboard/video-export`
            : route`/v1/comma/workspaces/${workspaceId}/whiteboards/${boardId}/video-export`;
        return ctx.session.account().pipe(
          Effect.flatMap((account) =>
            ctx.api.request(
              account,
              "POST",
              path,
              exportVideoResponseSchema,
              { ...body, format: body.format ?? "mp4" },
              IMAGE_OP_TIMEOUT_MS
            )
          ),
          Effect.map((data) => ({
            file_path: data.file_path,
            mime_type: data.mime_type || "video/mp4",
            name: data.name || "",
            size: data.size,
            duration_ms: data.duration_ms,
          }))
        );
      },
    },
    "whiteboard.normalizeMedia": {
      cancellable: true,
      doing: true,
      run: (p) => {
        const parsed = normalizeMediaSchema.safeParse(p);
        if (!parsed.success)
          throw CoreError.invalid("valid media normalize params are required");
        const {
          workspaceId,
          boardId,
          groupId,
          scope,
          taskConversationId,
          fileName,
          bytes,
          mimeType,
        } = parsed.data;
        const query = new URLSearchParams({
          task_conversation_id: taskConversationId,
          name: fileName,
        }).toString();
        const basePath =
          scope === "collaborator" && groupId
            ? route`/v1/comma/collaborations/${groupId}/${taskConversationId}/whiteboard/media-normalize`
            : route`/v1/comma/workspaces/${workspaceId}/whiteboards/${boardId}/media-normalize`;
        const timeoutMs =
          REQUEST_TIMEOUT_MS + Math.ceil(bytes.byteLength / 32_768) * 1_000;
        return ctx.session.account().pipe(
          Effect.flatMap((account) =>
            ctx.api.raw(account, "POST", `${basePath}?${query}`, {
              headers: [
                ["accept", "application/json"],
                ["content-type", mimeType],
              ],
              body: bytes,
              timeoutMs,
            })
          ),
          Effect.map((response) => {
            const data = parseJsonObject(response.body);
            const checked = normalizeMediaResponseSchema.safeParse(data);
            if (!checked.success) {
              throw new CoreError("server", "Invalid media normalize response");
            }
            return {
              file_path: checked.data.file_path,
              mime_type: checked.data.mime_type,
              name: checked.data.name || "",
              size: checked.data.size,
              natural_w: checked.data.natural_w,
              natural_h: checked.data.natural_h,
            };
          })
        );
      },
    },
    "whiteboard.readFile": {
      cancellable: true,
      run: (p) => {
        const parsed = readFileSchema.safeParse(p);
        if (!parsed.success) throw CoreError.invalid("groupId is required");
        const { groupId, filePath, scope, taskId } = parsed.data;
        if (!filePath) return Effect.succeed(null);
        const uploadName = extractUploadName(filePath);
        const requestPath =
          scope === "collaborator" && taskId && uploadName
            ? route`/v1/comma/collaborations/${groupId}/${taskId}/whiteboard/uploads/${uploadName}`
            : `${route`/v1/comma/groups/${groupId}/files`}?${new URLSearchParams({ path: filePath })}`;
        return ctx.session.account().pipe(
          Effect.flatMap((account) => ctx.api.raw(account, "GET", requestPath)),
          Effect.map((response) => ({
            bytes: response.body,
            type: header(response, "content-type") ?? "",
          })),
          Effect.orElseSucceed(() => null)
        );
      },
    },
    "whiteboard.runImageOp": {
      cancellable: true,
      doing: true,
      run: (p) => {
        const parsed = runImageOpSchema.safeParse(p);
        if (!parsed.success)
          throw CoreError.invalid("valid image op params are required");
        const { workspaceId, boardId, groupId, scope, ...body } = parsed.data;
        const path =
          scope === "collaborator" && groupId
            ? route`/v1/comma/collaborations/${groupId}/${body.task_conversation_id}/whiteboard/image-ops`
            : route`/v1/comma/workspaces/${workspaceId}/whiteboards/${boardId}/image-ops`;
        return ctx.session.account().pipe(
          Effect.flatMap((account) =>
            ctx.api.request(
              account,
              "POST",
              path,
              imageOpResponseSchema,
              body,
              IMAGE_OP_TIMEOUT_MS
            )
          ),
          Effect.map(
            (data): WhiteboardImageOpResult => ({
              file_path: data.file_path,
              mime_type: data.mime_type || "image/png",
              name: data.name || "",
              ...(data.size !== undefined ? { size: data.size } : {}),
              ...(data.natural_w !== undefined ? { natural_w: data.natural_w } : {}),
              ...(data.natural_h !== undefined ? { natural_h: data.natural_h } : {}),
              ...(data.action !== undefined ? { action: data.action } : {}),
              ...(data.source_node_id !== undefined
                ? { source_node_id: data.source_node_id }
                : {}),
              ...(data.task_conversation_id !== undefined
                ? { task_conversation_id: data.task_conversation_id }
                : {}),
              ...(data.layers !== undefined
                ? {
                    layers: data.layers.map((layer) => ({
                      file_path: layer.file_path,
                      mime_type: layer.mime_type,
                      ...(layer.label !== undefined ? { label: layer.label } : {}),
                      ...(layer.name !== undefined ? { name: layer.name } : {}),
                      ...(layer.size !== undefined ? { size: layer.size } : {}),
                      ...(layer.natural_w !== undefined
                        ? { natural_w: layer.natural_w }
                        : {}),
                      ...(layer.natural_h !== undefined
                        ? { natural_h: layer.natural_h }
                        : {}),
                    })),
                  }
                : {}),
            })
          )
        );
      },
    },
  });
}
