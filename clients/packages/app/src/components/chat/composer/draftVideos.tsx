import type { FileSource } from "@comma/core-client";
import {
  isGroupUploadPath,
  isTaskFilePath,
  MAX_ATTACHMENTS_PER_MESSAGE,
  type DraftAttachment,
} from "@comma/core/chat";
import type { AiInputAttachment } from "@comma/ui/components/ai-input";
import { useCallback, useEffect, useMemo, useState, type ReactNode } from "react";
import { groupFileSource } from "../../../runtime-files/fileSources";
import {
  inlineMediaTypeOf,
  type InlineMediaType,
} from "../../../runtime-files/inlineMedia";
import { useFileStream, type FileStream } from "../../../runtime-files/useFileStream";

type VideoType = Extract<InlineMediaType, `video/${string}`>;

/** The Group and conversation a draft's files upload to. */
export type DraftFiles = { groupId: string; conversationId: string };

/** The type a staged file plays as: only the videos a message plays in place. */
export function draftVideoType(attachment: Pick<DraftAttachment, "name">) {
  const type = inlineMediaTypeOf({ fileName: attachment.name });
  return type?.startsWith("video/") ? (type as VideoType) : undefined;
}

type Request = { id: string; source: FileSource; type: VideoType };

const NO_STREAMS: ReadonlyMap<string, FileStream> = new Map();

/** Holds the stream of one staged video while it is staged, and says how it goes. */
function DraftVideoStream({
  id,
  onStream,
  source,
  type,
}: Request & { onStream: (id: string, stream: FileStream | undefined) => void }) {
  const stream = useFileStream(source, type);
  // The stream is a new object each render: its status and URL are what change.
  const url = stream.status === "ready" ? stream.url : undefined;
  const status = stream.status === "ready" ? undefined : stream.status;
  useEffect(() => {
    onStream(id, url !== undefined ? { status: "ready", url } : { status: status! });
  }, [id, onStream, status, url]);
  useEffect(() => () => onStream(id, undefined), [id, onStream]);
  return null;
}

/**
 * The streams of the draft's uploaded videos (`fileStream`), by attachment id, and the holders that keep them open
 * while the composer shows them. A video plays from its upload in the Group, read in ranges, so neither the window
 * nor the core holds its bytes; one still uploading has no stream yet. A video that leaves the draft (removed, sent,
 * or the composer gone) lets its stream go. At most a message's attachments are held at once.
 */
export function useDraftVideoStreams(
  attachments: readonly DraftAttachment[],
  files: DraftFiles | undefined
): { holders: ReactNode; streamOf: (id: string) => FileStream | undefined } {
  const groupId = files?.groupId;
  const conversationId = files?.conversationId;
  const requests = useMemo(
    () =>
      groupId && conversationId
        ? attachments
            .flatMap((attachment): Request[] => {
              const type = draftVideoType(attachment);
              const path = attachment.path;
              return type &&
                attachment.status === "uploaded" &&
                path &&
                (isGroupUploadPath(path) || isTaskFilePath(path))
                ? [
                    {
                      id: attachment.id,
                      source: groupFileSource(groupId, conversationId, path),
                      type,
                    },
                  ]
                : [];
            })
            .slice(0, MAX_ATTACHMENTS_PER_MESSAGE)
        : [],
    [attachments, conversationId, groupId]
  );
  const [streams, setStreams] = useState(NO_STREAMS);
  const onStream = useCallback((id: string, stream: FileStream | undefined) => {
    setStreams((current) => {
      const before = current.get(id);
      if (
        before?.status === stream?.status &&
        (before?.status !== "ready" ||
          (stream?.status === "ready" && before.url === stream.url))
      )
        return current;
      const next = new Map(current);
      if (stream) next.set(id, stream);
      else next.delete(id);
      return next;
    });
  }, []);
  const holders = requests.map((request) => (
    <DraftVideoStream
      key={JSON.stringify([request.id, request.source])}
      onStream={onStream}
      {...request}
    />
  ));
  // Only a video still held has a stream: one that left the draft has no tile.
  const streamOf = useMemo(() => {
    const held = new Set(requests.map((request) => request.id));
    return (id: string): FileStream | undefined =>
      held.has(id) ? (streams.get(id) ?? { status: "opening" }) : undefined;
  }, [requests, streams]);
  return { holders, streamOf };
}

/**
 * How a staged video shows: its tile's state and the stream it plays, or `undefined` for the file chip. A video
 * uploads under a spinner and plays once its stream (`streamOf`) opens; one with no stream to play (none is held for
 * it, or none could open) is the file it was.
 */
export function draftVideoTile(
  attachment: Pick<DraftAttachment, "status">,
  stream: FileStream | undefined
): { state: NonNullable<AiInputAttachment["state"]>; mediaSrc?: string } | undefined {
  if (attachment.status === "failed") return { state: "error" };
  if (attachment.status === "uploading") return { state: "loading" };
  if (!stream || stream.status === "failed" || stream.status === "unsupported")
    return undefined;
  return stream.status === "ready"
    ? { state: "ready", mediaSrc: stream.url }
    : { state: "loading" };
}
