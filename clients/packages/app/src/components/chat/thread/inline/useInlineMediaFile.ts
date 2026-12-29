import { useCall } from "@comma/core-client";
import { useCommaLocale } from "@comma/i18n/react";
import type { ChatPanelMediaDownloadAction } from "@comma/ui/components/chat-panel";
import { useEffect, useMemo, useState } from "react";
import { createFileDownloadCapability } from "../../../../runtime-files/fileDownloads";
import {
  conversationFileLink,
  conversationFileSource,
  conversationFileSourceKey,
  readConversationFileParts,
  resolveConversationFile,
  saveConversationFile,
  type ConversationFileSource,
} from "../../../../runtime-files/fileSources";
import type { InlineMediaType } from "../../../../runtime-files/inlineMedia";
import { useFileStream } from "../../../../runtime-files/useFileStream";
import { useDriveObjectUrl } from "../../../drive/useDriveObjectUrl";
import type { ChatRegistryAttempt } from "../../ChatProvider";

/** What a message gives each video or sound that plays in it. */
export type InlineMediaFileOptions = {
  /** Bytes are requested only once the message has come near the viewport. */
  active: boolean;
  beginAttempt?:
    | (() => Pick<ChatRegistryAttempt, "signal" | "isCurrent" | "release">)
    | undefined;
  mediaType: InlineMediaType;
  /** It cannot be played: the message shows its file card instead. */
  onUnavailable: (position: number) => void;
  /** The attachment's position in its message; identifies it to the owner. */
  position: number;
  /** Identity-stable per attachment: a new object restarts the request. */
  source: ConversationFileSource;
};

/**
 * The file of a video or a sound that plays in its message, from the same
 * conversation attachment source the file card downloads and previews, so
 * authorization stays with that one owner. Where the host streams (the desktop
 * app), the player reads the ranges it needs from the core's `fileStream` URL,
 * so a file of any size plays; on the web it reads them from the server's media
 * URL. A renewed URL (a new session generation, a media URL minted again) has
 * the same `key`, by which the player keeps its position. Where the host can
 * only read whole, the core reads the bytes up to its 10 MB bound. A file that
 * cannot be read reports `onUnavailable`.
 */
export function useInlineMediaFile({
  active,
  beginAttempt,
  mediaType,
  onUnavailable,
  position,
  source,
}: InlineMediaFileOptions) {
  const locale = useCommaLocale();
  const call = useCall();
  const key = conversationFileSourceKey(source);
  const fileSource = useMemo(() => conversationFileSource(source), [source]);
  const stream = useFileStream(active ? fileSource : undefined, mediaType);
  // Read a part at a time, at any size, only where the host cannot stream (a Task's on a machine, on the web).
  const wholeRead = stream.status === "unsupported";
  const streamFailed = stream.status === "failed";
  const streamUrl = stream.status === "ready" ? stream.url : undefined;
  const [loaded, setLoaded] = useState<{ blob: Blob; key: string }>();
  const blob = loaded?.key === key ? loaded.blob : undefined;
  const blobUrl = useDriveObjectUrl(blob);
  const url = streamUrl ?? blobUrl;

  useEffect(() => {
    if (active && streamFailed) onUnavailable(position);
  }, [active, onUnavailable, position, streamFailed]);

  useEffect(() => {
    if (!active || !wholeRead) return undefined;
    const controller = new AbortController();
    const attempt = beginAttempt?.();
    const signal = attempt
      ? AbortSignal.any([controller.signal, attempt.signal])
      : controller.signal;
    let current = true;
    void readConversationFileParts(
      call,
      source
    )(signal).then(
      (bytes) => {
        if (!current || signal.aborted || (attempt && !attempt.isCurrent())) return;
        if (bytes.size === 0) {
          onUnavailable(position);
          return;
        }
        // The endpoint may answer with a generic content type; the decoder is
        // handed the allowlisted type the attachment was admitted under.
        setLoaded({ blob: new Blob([bytes], { type: mediaType }), key });
      },
      () => {
        if (current && !signal.aborted) onUnavailable(position);
      }
    );
    return () => {
      current = false;
      controller.abort();
      attempt?.release();
    };
  }, [
    active,
    call,
    beginAttempt,
    key,
    mediaType,
    onUnavailable,
    position,
    source,
    wholeRead,
  ]);

  // Bytes already read are reused; a streamed file is read for the action.
  const resolveBytes = useMemo(
    () =>
      blob
        ? async () => blob
        : (signal?: AbortSignal) => resolveConversationFile(call, source, signal),
    [blob, call, source]
  );
  // The desktop saves it into Downloads as it arrives, and a browser downloads
  // it from its media URL: either at any size.
  const save = useMemo(() => saveConversationFile(call, source), [call, source]);
  const link = useMemo(() => conversationFileLink(call, source), [call, source]);
  const parts = useMemo(() => readConversationFileParts(call, source), [call, source]);
  const download = useMemo(
    (): ChatPanelMediaDownloadAction => ({
      capability: createFileDownloadCapability(
        resolveBytes,
        { locale },
        { save, link, parts }
      ),
      fileName: source.fileName,
      ...(source.size === undefined ? {} : { fileSize: source.size }),
    }),
    [resolveBytes, locale, save, link, parts, source.fileName, source.size]
  );

  return { download, key, link, parts, resolveBytes, save, streamUrl, url };
}
