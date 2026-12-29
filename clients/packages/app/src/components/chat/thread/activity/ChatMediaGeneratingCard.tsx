import type { ChatMediaKind } from "@comma/core/chat";
import { uiClock } from "@comma/ui/clock";
import { ChatPanelAudio } from "@comma/ui/components/chat-panel";
import { isReducedMotionEnabled } from "@comma/ui/tokens";
import { memo, useEffect, useLayoutEffect, useRef, useState } from "react";
import { useCommaUiThemeName } from "../../../commaUiTheme";
import { MediaCanvas, type CanvasMediaKind, type MediaCanvasLook } from "./mediaStage";

/** Keeps a `MediaCanvas` in the box for as long as it is mounted. */
function useMediaCanvas(kind: CanvasMediaKind, nodeId: string, active: boolean) {
  const isDark = useCommaUiThemeName() === "Dark mode";
  const boxRef = useRef<HTMLDivElement | null>(null);
  const mediaRef = useRef<MediaCanvas | undefined>(undefined);
  const lookRef = useRef<MediaCanvasLook>({ active, isDark, nodeId });
  useLayoutEffect(() => {
    lookRef.current = { active, isDark, nodeId };
    mediaRef.current?.show(lookRef.current);
  }, [active, isDark, nodeId]);
  useLayoutEffect(() => {
    if (!boxRef.current) return undefined;
    const media = new MediaCanvas(boxRef.current, kind, lookRef.current);
    mediaRef.current = media;
    return () => {
      mediaRef.current = undefined;
      media.dispose();
    };
  }, [kind]);
  return { boxRef, mediaRef };
}

/** The player a sound comes in, with nothing to play yet: its Play opens into the loading ring. */
function AudioGenerating() {
  const [pending, setPending] = useState(isReducedMotionEnabled);
  useEffect(() => setPending(true), []);
  return <ChatPanelAudio pending={pending} />;
}

function CanvasGenerating({
  active,
  kind,
  nodeId,
}: {
  active: boolean;
  kind: CanvasMediaKind;
  nodeId: string;
}) {
  const { boxRef } = useMediaCanvas(kind, nodeId, active);
  return (
    <div
      aria-hidden="true"
      className="comma-chat-media-generating-card-canvas"
      ref={boxRef}
    />
  );
}

/**
 * An image, a video or a sound being made: a card of the size its medium comes
 * in, under the chat's activity line, or filling the slot of an attachment
 * whose image is still loading (`fill`). It says nothing and takes no press.
 */
export const ChatMediaGeneratingCard = memo(function ChatMediaGeneratingCard({
  kind,
  nodeId,
  surfaceActive = true,
  fill = false,
}: {
  kind: ChatMediaKind;
  /** Seeds an image's wave. */
  nodeId: string;
  /** False when the conversation surface is retained but not visible. */
  surfaceActive?: boolean | undefined;
  /** Fill the positioned parent card (`inset: 0`) for seamless loading-slot handoff. */
  fill?: boolean | undefined;
}) {
  return (
    <div
      aria-busy="true"
      className={
        fill
          ? "comma-chat-media-generating-card comma-chat-media-generating-card--fill"
          : "comma-chat-media-generating-card"
      }
      data-fill={fill ? "true" : undefined}
      data-kind={kind}
      data-testid={`chat-${kind}-generating-card`}
    >
      {kind === "audio" ? (
        <AudioGenerating />
      ) : (
        <CanvasGenerating active={surfaceActive} kind={kind} nodeId={nodeId} />
      )}
    </div>
  );
});

/**
 * How long a player that has its file may take to show a frame. A browser that
 * saves data loads none before Play, and the canvas must not hide Play.
 */
const VIDEO_FRAME_WAIT_MS = 4_000;

/** Calls `shown` once what the canvas covers can be seen, or `gone` if it never will. */
function whenShown(
  kind: CanvasMediaKind,
  box: HTMLElement,
  shown: (image?: HTMLImageElement) => void,
  gone: () => void
): () => void {
  const left = new AbortController();
  // Media events do not bubble; the box hears them on their way down.
  const options = { capture: true, signal: left.signal };
  if (kind === "image") {
    const image = box.querySelector<HTMLImageElement>(
      "img.chat-panel-image-group-card-content"
    );
    if (!image) {
      gone();
    } else if (image.complete && image.naturalWidth > 0) {
      shown(image);
    } else {
      image.addEventListener("load", () => shown(image), options);
      image.addEventListener("error", gone, options);
    }
    return () => left.abort();
  }
  const video = box.querySelector("video");
  // No player yet: its file is still being opened, and the player mounts a new canvas.
  if (!video) return () => {};
  if (video.readyState >= HTMLMediaElement.HAVE_CURRENT_DATA) {
    shown();
    return () => {};
  }
  const cancel = uiClock.after(VIDEO_FRAME_WAIT_MS, shown);
  video.addEventListener("loadeddata", () => shown(), options);
  video.addEventListener("error", gone, options);
  return () => {
    cancel();
    left.abort();
  };
}

/**
 * Over a medium that came in live: goes on as the placeholder did until the
 * medium can be seen, then uncovers it and unmounts. Under reduced motion there
 * is nothing to see.
 */
export const ChatMediaLandingOverlay = memo(function ChatMediaLandingOverlay({
  kind,
  nodeId,
  onLanded,
}: {
  kind: CanvasMediaKind;
  nodeId: string;
  /** Called once it is uncovered. A video still being opened never calls it. */
  onLanded: () => void;
}) {
  const [landed, setLanded] = useState(isReducedMotionEnabled);
  const { boxRef, mediaRef } = useMediaCanvas(kind, nodeId, true);
  const onLandedRef = useRef(onLanded);
  useLayoutEffect(() => {
    onLandedRef.current = onLanded;
  }, [onLanded]);

  // After every layout effect: the player puts its <video> in its box in one of
  // its own, which runs after this child's.
  useEffect(() => {
    if (landed) {
      onLandedRef.current();
      return undefined;
    }
    const box = boxRef.current?.parentElement;
    if (!box) return undefined;
    const end = () => {
      mediaRef.current?.dispose();
      setLanded(true);
    };
    return whenShown(kind, box, (image) => mediaRef.current?.land(end, image), end);
  }, [boxRef, kind, landed, mediaRef]);

  if (landed) return null;
  return (
    <div
      aria-hidden="true"
      className="comma-chat-media-landing-canvas"
      data-kind={kind}
      data-testid={`chat-${kind}-reveal-canvas`}
      ref={boxRef}
    />
  );
});
