import type {
  ChatAttachment,
  InlineAudioMediaType,
  InlineVideoMediaType,
} from "@comma/core/chat";
import { useCallback, useMemo, useState } from "react";
import { inlineMediaTypeOf } from "../../../../runtime-files/inlineMedia";
import type { ThreadFileSource } from "../threadContexts";

/** An attachment that plays in its message, by its position there. */
export type InlineMedia = { position: number } & (
  | { kind: "video"; mediaType: InlineVideoMediaType }
  | { kind: "audio"; mediaType: InlineAudioMediaType }
);

export function useInlineMedia(
  attachments: ChatAttachment[],
  inlineMediaSection: boolean,
  sourceContext: ThreadFileSource | undefined
) {
  // Those that settled without a playable stream, for the life of the message.
  const [failedPositions, setFailedPositions] = useState<ReadonlySet<number>>(
    () => new Set()
  );
  const inlineMedia = useMemo(
    () =>
      attachments.flatMap((attachment, position): InlineMedia[] => {
        if (
          !inlineMediaSection ||
          !sourceContext ||
          attachment.blockType !== "file" ||
          attachment.attachmentIndex === undefined ||
          failedPositions.has(position)
        ) {
          return [];
        }
        const mediaType = inlineMediaTypeOf(attachment);
        if (mediaType?.startsWith("video/")) {
          return [
            { kind: "video", mediaType: mediaType as InlineVideoMediaType, position },
          ];
        }
        if (mediaType?.startsWith("audio/")) {
          return [
            { kind: "audio", mediaType: mediaType as InlineAudioMediaType, position },
          ];
        }
        return [];
      }),
    [attachments, failedPositions, inlineMediaSection, sourceContext]
  );
  const handleMediaUnavailable = useCallback((position: number) => {
    setFailedPositions((current) =>
      current.has(position) ? current : new Set(current).add(position)
    );
  }, []);
  return { handleMediaUnavailable, inlineMedia };
}
