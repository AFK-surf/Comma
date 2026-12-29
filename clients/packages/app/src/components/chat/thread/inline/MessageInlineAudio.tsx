import type { InlineAudioMediaType } from "@comma/core/chat";
import { ChatPanelAudio } from "@comma/ui/components/chat-panel";
import { useCallback, useEffect, type SyntheticEvent } from "react";
import { useInlineMediaFile, type InlineMediaFileOptions } from "./useInlineMediaFile";

/**
 * Plays an agent's sound in the message (`useInlineMediaFile`), in the bar its
 * placeholder was. One that came in live (`landing`) stands as the placeholder
 * did until it can be played, and Play then closes out of its loading ring; any
 * other shows Play at once.
 */
export function MessageInlineAudio({
  landing = false,
  onLanded,
  testId,
  ...options
}: InlineMediaFileOptions & {
  landing?: boolean | undefined;
  mediaType: InlineAudioMediaType;
  /** Called once a sound that came in live can be played. */
  onLanded?: ((position: number) => void) | undefined;
  testId: string;
}) {
  const { onUnavailable, position, source } = options;
  const { download, key, url } = useInlineMediaFile(options);
  const playable = url !== undefined;
  useEffect(() => {
    if (landing && playable) onLanded?.(position);
  }, [landing, onLanded, playable, position]);
  const handleMediaError = useCallback(
    (event: SyntheticEvent<HTMLDivElement>) => {
      if (event.target instanceof HTMLAudioElement) onUnavailable(position);
    },
    [onUnavailable, position]
  );
  return (
    <div
      className="comma-chat-inline-audio"
      data-testid={testId}
      onErrorCapture={handleMediaError}
    >
      <ChatPanelAudio
        download={download}
        label={source.fileName}
        pending={landing && !playable}
        sourceKey={key}
        src={url}
      />
    </div>
  );
}
