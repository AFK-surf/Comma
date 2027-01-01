import { useCall } from "@comma/core-client";
import {
  attachmentUploadFailure,
  attachmentErrorMessage,
  MAX_ATTACHMENT_BYTES,
  isImageAttachment,
  isTranscodedImageAttachment,
  MAX_ATTACHMENTS_PER_MESSAGE,
  type AttachmentUploadInput,
} from "@comma/core/chat";
import { useCommaMessages } from "@comma/i18n/react";
import { getNativeBridge } from "@comma/native-bridge";
import { toast } from "@comma/ui/components/toast";
import { useCallback, useEffect, useId, useRef, useState } from "react";
import { inlineMediaKindOf } from "../../../runtime-files/inlineMedia";
import { fitImageAttachment } from "../../chat/channel/fitImageAttachment";
import type { IntakeUpload } from "../../chat/composer/fileIntake";
import { readAsBase64, stationUploadMaxBytes } from "./stationUpload";

/** A file put where its Task runs: a workspace file of the Router chat, or a file on the station. */
export type TaskUpload = { name: string; path: string; size: number };

/** A file staged for the new Task, and its upload to the place it was last chosen for. */
export type TaskAttachment = IntakeUpload & {
  file: AttachmentUploadInput;
  /** What its tile shows: an image's picture, a video's first frame (and the video, to play), or the file's name. */
  kind: "image" | "video" | "file";
  /** An image's or a video's own bytes as a blob URL, for its tile. */
  localUrl?: string | undefined;
  /** Where its upload goes: the cloud (`cloud`) or a station's id; none until the window knows where the Task runs. */
  place: string | undefined;
  /** Counts its uploads, so an answer for one started before is not taken as the one under way. */
  attempt: number;
  upload?: TaskUpload | undefined;
  /**
   * It cannot go as it is: too many files (anywhere), or too large for a station (`size`, which another place is tried
   * for again). No upload is tried for it.
   */
  refused?: "count" | "size" | undefined;
};

let nextAttachmentId = 0;

const TASK_UPLOAD_CAS_MAX = 64;
// Scoped to the CoreClient's memoized `call` function for immutable cloud VFS uploads (`to === cloud`)
// so receipts survive dialog reopens without leaking across client instances or tests.
// Station uploads (`to !== cloud`) are one-shot staging files consumed on task submit and use per-draft cache only.
const taskUploadCasByCall = new WeakMap<object, Map<string, TaskUpload>>();

function getTaskUploadCas(call: object): Map<string, TaskUpload> {
  let cache = taskUploadCasByCall.get(call);
  if (!cache) {
    cache = new Map<string, TaskUpload>();
    taskUploadCasByCall.set(call, cache);
  }
  return cache;
}

function putTaskUploadCas(
  cache: Map<string, TaskUpload>,
  key: string,
  value: TaskUpload
) {
  if (cache.has(key)) cache.delete(key);
  while (cache.size >= TASK_UPLOAD_CAS_MAX) {
    const oldest = cache.keys().next().value;
    if (oldest === undefined) break;
    cache.delete(oldest);
  }
  cache.set(key, value);
}

// Synchronous 128-bit (four independent 32-bit lanes) content digest over all bytes:
// zero async ticks / threadpool copies, deterministic across browsers and jsdom.
function digestUploadBytes(bytes: Uint8Array): string {
  let h1 = 0x811c9dc5;
  let h2 = 0x9e3779b9;
  let h3 = 0x243f6a88;
  let h4 = 0xb7e15162;
  const len = bytes.length;
  for (let i = 0; i < len; i++) {
    const b = bytes[i]!;
    h1 = Math.imul(h1 ^ b, 0x01000193) >>> 0;
    h2 = Math.imul(h2 ^ ((b + i * 31) & 0xff), 0x85ebca6b) >>> 0;
    h3 = Math.imul(h3 ^ ((b ^ (i & 0xff)) + 1), 0xc2b2ae35) >>> 0;
    h4 = Math.imul(h4 ^ ((b + (i >>> 8)) & 0xff), 0x27d4eb2f) >>> 0;
  }
  h1 = (h1 ^ len) >>> 0;
  h2 = (h2 ^ Math.imul(len, 0x9e3779b1)) >>> 0;
  return (
    h1.toString(16).padStart(8, "0") +
    h2.toString(16).padStart(8, "0") +
    h3.toString(16).padStart(8, "0") +
    h4.toString(16).padStart(8, "0")
  );
}

function makeCancelledError(): Error {
  return Object.assign(new Error("cancelled"), { code: "cancelled" });
}

/**
 * The files of a Task being made, taken as the composer takes them and uploaded as each is added, to where the Task
 * runs: the workspace's Router chat for the cloud (`chat.uploadTaskFile`), else the chosen station (`stations.upload`).
 * Choosing another place uploads them all again there; with no place yet, they wait for one. `uploads()` waits for
 * those under way.
 */
export function useTaskAttachments({
  cloud,
  place,
  workspace,
}: {
  /** The place id that means Comma's cloud. */
  cloud: string;
  place: string | undefined;
  workspace: string;
}) {
  const call = useCall();
  const messages = useCommaMessages();
  const transcodesImages = getNativeBridge().os === "macos";
  const heicToastId = `new-task-heic-${useId()}`;
  const [attachments, setAttachments] = useState<TaskAttachment[]>([]);
  const attachmentsRef = useRef(attachments);
  attachmentsRef.current = attachments;
  const mountedRef = useRef(true);
  // The upload under way for each file, at its place and attempt.
  const inFlight = useRef(new Map<string, Promise<TaskUpload>>());
  // Cached fitted attachment per id so switching target or retrying does not re-decode.
  const fittedById = useRef(new Map<string, Promise<AttachmentUploadInput>>());
  // Draft-scoped station CAS: reuses uncommitted station staging receipts during target switches
  // within one open dialog, cleared on unmount so each submitted task uploads a fresh staging file.
  const draftStationCas = useRef(new Map<string, TaskUpload>());

  const start = useCallback(
    (attachment: TaskAttachment) => {
      const { attempt, id, place: to } = attachment;
      if (to === undefined) return;
      const settle = (patch: Partial<TaskAttachment>) => {
        if (!mountedRef.current) return;
        setAttachments((current) =>
          current.map((a) =>
            a.id === id && a.attempt === attempt ? { ...a, ...patch } : a
          )
        );
      };
      const isHeic =
        transcodesImages && isTranscodedImageAttachment(attachment.file.name);
      const canFit =
        isHeic ||
        (isImageAttachment(attachment.file.name) &&
          !/\.gif$/i.test(attachment.file.name));
      // A station takes 8 MB at most: non-images and GIFs (never resized) fail before reading bytes.
      if (!canFit && to !== cloud && attachment.file.size > stationUploadMaxBytes) {
        inFlight.current.delete(id);
        settle({
          status: "failed",
          error: { code: "station_size" },
          refused: "size",
        });
        return;
      }
      let upload: Promise<TaskUpload> | undefined;
      const isLive = () => mountedRef.current && inFlight.current.get(id) === upload;
      const run = async (): Promise<TaskUpload> => {
        let file = attachment.file;
        if (canFit) {
          let pendingFit = fittedById.current.get(id);
          if (!pendingFit) {
            pendingFit = (async () => {
              let source = attachment.file;
              if (isHeic) {
                const rawBytes = new Uint8Array(await source.data.arrayBuffer());
                if (!mountedRef.current) throw makeCancelledError();
                const out = await call("whiteboard.transcodeImage", {
                  bytes: rawBytes,
                  name: source.name,
                  mediaType: source.data.type || "image/heic",
                });
                const transcoded = new File(
                  [out.bytes as Uint8Array<ArrayBuffer>],
                  out.name,
                  { type: out.mediaType }
                );
                source = {
                  data: transcoded,
                  name: out.name,
                  size: transcoded.size,
                };
              }
              return fitImageAttachment(source);
            })();
            const cached = pendingFit;
            cached.catch(() => {
              if (fittedById.current.get(id) === cached) {
                fittedById.current.delete(id);
              }
            });
            fittedById.current.set(id, pendingFit);
          }
          file = await pendingFit;
          if (!isLive()) throw makeCancelledError();
          if (file !== attachment.file) {
            const live = attachmentsRef.current.find((a) => a.id === id);
            const needsUrl =
              mountedRef.current &&
              live !== undefined &&
              live.kind === "image" &&
              live.localUrl === undefined;
            settle({
              file,
              name: file.name,
              size: file.size,
              ...(needsUrl ? { localUrl: URL.createObjectURL(file.data) } : {}),
            });
          }
          if (to !== cloud && file.size > stationUploadMaxBytes) {
            if (inFlight.current.get(id) === upload) inFlight.current.delete(id);
            settle({
              status: "failed",
              error: { code: "station_size" },
              refused: "size",
            });
            throw Object.assign(
              new Error(attachmentErrorMessage({ code: "station_size" })),
              { code: "station_size" }
            );
          }
        }
        const bytes =
          to === cloud ? new Uint8Array(await file.data.arrayBuffer()) : undefined;
        const base64 = to === cloud ? undefined : await readAsBase64(file.data);
        const digest =
          bytes !== undefined
            ? digestUploadBytes(bytes)
            : digestUploadBytes(new TextEncoder().encode(base64!));
        // Final cancellation barrier after all async reads/digests and immediately before RPC dispatch.
        if (!isLive()) throw makeCancelledError();
        const cas = to === cloud ? getTaskUploadCas(call) : draftStationCas.current;
        const casKey = `${workspace}\0${to}\0${file.name}\0${file.size}\0${digest}`;
        const hit = cas.get(casKey);
        if (hit) return hit;
        const done =
          to === cloud
            ? await call("chat.uploadTaskFile", {
                workspaceId: workspace,
                name: file.name,
                bytes: bytes!,
              })
            : await call("stations.upload", {
                workspace,
                station: to,
                name: file.name,
                bytes: base64!,
              });
        if (!isLive()) throw makeCancelledError();
        putTaskUploadCas(cas, casKey, done);
        return done;
      };
      upload = run();
      inFlight.current.set(id, upload);
      upload.then(
        (done) => {
          if (!isLive()) return;
          settle({ status: "uploaded", upload: done, error: undefined });
        },
        (failure: unknown) => {
          if (!isLive()) return;
          const code =
            typeof failure === "object" && failure !== null && "code" in failure
              ? (failure as { code?: unknown }).code
              : undefined;
          if (code === "station_size" || code === "cancelled") return;
          settle({
            status: "failed",
            error: attachmentUploadFailure(
              failure,
              to === cloud ? MAX_ATTACHMENT_BYTES : "station"
            ),
          });
        }
      );
    },
    [call, cloud, transcodesImages, workspace]
  );

  const attach = useCallback(
    (files: AttachmentUploadInput[]) => {
      // A browser cannot decode HEIC/HEIF and the runtime cannot read it either, so with no host transcoder on this
      // path the file is turned away with guidance, as the composer turns it away.
      const admitted = transcodesImages
        ? files
        : files.filter((file) => !isTranscodedImageAttachment(file.name));
      if (admitted.length !== files.length)
        toast.error(() => messages.chat_heic_unsupported_browser(), {
          id: heicToastId,
          testId: "chat-heic-unsupported",
        });
      const staged = attachmentsRef.current.length;
      const added = admitted.map((file, index): TaskAttachment => {
        const isHeic = isTranscodedImageAttachment(file.name);
        // A video goes as the composer would paint it in a message: only the formats every renderer plays.
        const kind =
          isImageAttachment(file.name) || isHeic
            ? "image"
            : inlineMediaKindOf({ fileName: file.name }) === "video"
              ? "video"
              : "file";
        const refused = staged + index >= MAX_ATTACHMENTS_PER_MESSAGE;
        return {
          attempt: 0,
          file,
          id: `task-file-${nextAttachmentId++}`,
          kind,
          name: file.name,
          place,
          size: file.size,
          ...(refused
            ? {
                error: { code: "too_many" as const },
                refused: "count" as const,
                status: "failed" as const,
              }
            : { status: "uploading" as const }),
          ...(kind === "file" || isHeic
            ? {}
            : { localUrl: URL.createObjectURL(file.data) }),
        };
      });
      if (added.length === 0) return;
      setAttachments((current) => [...current, ...added]);
      for (const attachment of added) if (!attachment.refused) start(attachment);
    },
    [heicToastId, messages, place, start, transcodesImages]
  );

  // Another place chosen: each file goes up again there; if the place becomes undefined, hold in-flight work.
  useEffect(() => {
    if (place === undefined) {
      inFlight.current.clear();
      const parked = attachmentsRef.current.flatMap((a) =>
        a.place === undefined || a.refused === "count"
          ? []
          : [
              {
                ...a,
                attempt: a.attempt + 1,
                place: undefined,
                status: "uploading" as const,
                upload: undefined,
                error: undefined,
                refused: undefined,
              },
            ]
      );
      if (parked.length === 0) return;
      const byId = new Map(parked.map((a) => [a.id, a]));
      setAttachments((current) => current.map((a) => byId.get(a.id) ?? a));
      return;
    }
    const moved = attachmentsRef.current.flatMap((a) =>
      a.place === place || a.refused === "count"
        ? []
        : [
            {
              ...a,
              attempt: a.attempt + 1,
              place,
              status: "uploading" as const,
              upload: undefined,
              error: undefined,
              refused: undefined,
            },
          ]
    );
    if (moved.length === 0) return;
    const byId = new Map(moved.map((a) => [a.id, a]));
    setAttachments((current) => current.map((a) => byId.get(a.id) ?? a));
    for (const attachment of moved) start(attachment);
  }, [place, start]);

  const remove = useCallback((id: string) => {
    const gone = attachmentsRef.current.find((a) => a.id === id);
    if (gone?.localUrl) URL.revokeObjectURL(gone.localUrl);
    inFlight.current.delete(id);
    fittedById.current.delete(id);
    setAttachments((current) => current.filter((a) => a.id !== id));
  }, []);

  const retry = useCallback(
    (id: string) => {
      const failed = attachmentsRef.current.find((a) => a.id === id);
      if (!failed || failed.refused || failed.status !== "failed") return;
      const again = {
        ...failed,
        attempt: failed.attempt + 1,
        status: "uploading" as const,
        error: undefined,
      };
      setAttachments((current) => current.map((a) => (a.id === id ? again : a)));
      start(again);
    },
    [start]
  );

  // The tiles' blob URLs and all in-flight async work go with the window.
  useEffect(() => {
    mountedRef.current = true;
    const activeInFlight = inFlight.current;
    const activeFitted = fittedById.current;
    const activeStationCas = draftStationCas.current;
    return () => {
      mountedRef.current = false;
      activeInFlight.clear();
      activeFitted.clear();
      activeStationCas.clear();
      for (const a of attachmentsRef.current)
        if (a.localUrl) URL.revokeObjectURL(a.localUrl);
    };
  }, []);

  /** Every staged file's upload at the place chosen now, once those under way have landed. */
  const uploads = useCallback(
    () =>
      Promise.all(
        attachmentsRef.current.map(
          (a) =>
            inFlight.current.get(a.id) ??
            Promise.reject(new Error(attachmentErrorMessage(a.error)))
        )
      ),
    []
  );

  return {
    attach,
    attachments,
    anyFailed: attachments.some((a) => a.status === "failed"),
    remove,
    retry,
    uploads,
  };
}
