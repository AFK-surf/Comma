import {
  type RefObject,
  useCallback,
  useEffect,
  useId,
  useLayoutEffect,
  useState,
} from "react";
import { uiClock } from "../../clock";
import { isReducedMotionEnabled, spacing } from "../../tokens";
import type { ChatPanelMediaDownloadController } from "./ChatPanelMediaDownloadControl";
import type { MediaPlaybackController } from "./ChatPanelMediaPlayer";
import {
  type ChatPanelPictureInPicturePicture,
  useChatPanelMediaSurface,
} from "./ChatPanelPictureInPicture";

/**
 * A player counts as back this far before it scrolls into view, so the reader
 * never sees the place it left.
 */
const returnMargin = spacing["6xl"];

/** A way back that has not brought the player into view by then was interrupted. */
const returnDeadlineMs = 1500;

const scrollPlayerIntoView = (player: HTMLElement) =>
  player.scrollIntoView({
    behavior: isReducedMotionEnabled() ? "instant" : "smooth",
    block: "center",
  });

interface FloatingPlayerOptions {
  controller: MediaPlaybackController;
  /** A sound's: its window has Download, as its bar does. */
  downloadController?: ChatPanelMediaDownloadController | undefined;
  /** Another surface shows it (full window), so it needs no window of its own. */
  held?: boolean;
  picture?: ChatPanelPictureInPicturePicture;
  playerRef: RefObject<HTMLElement | null>;
  title: string;
}

/**
 * Moves what plays out of view into the floating window. A video's window stays
 * until the reader ends it: the picture is in it, and its frame says so. A
 * sound's own bar stays whole, so its window goes once that bar is back in view.
 */
export const useFloatingPlayer = ({
  controller,
  downloadController,
  held = false,
  picture,
  playerRef,
  title,
}: FloatingPlayerOptions) => {
  const {
    keepMounted,
    pictureInPicture: store,
    reveal: revealSurface,
    revealPlayer,
    returnLabel,
    visible: surfaceVisible,
  } = useChatPanelMediaSurface();
  const owner = useId();
  const [inView, setInView] = useState(true);
  const [floating, setFloating] = useState(false);
  // One the reader brought back stays in its place until they have seen it
  // there; only leaving the view after that floats it again.
  const [returning, setReturning] = useState(false);
  const [returnRequested, setReturnRequested] = useState(false);
  const seen = inView && surfaceVisible !== false;
  if (returning && seen) setReturning(false);
  const floats =
    !held &&
    (floating
      ? picture !== undefined || !seen
      : store !== undefined && controller.isPlaying && !seen && !returning);
  if (floats !== floating) setFloating(floats);

  // From the first moment it plays: one its surface unmounts has no window to go to.
  const keeps =
    store !== undefined &&
    (held || controller.isPlaying || floating || returning || returnRequested);
  useLayoutEffect(() => (keeps ? keepMounted?.() : undefined), [keepMounted, keeps]);

  useEffect(() => {
    if (!store) return undefined;
    const player = playerRef.current!;
    const observer = new IntersectionObserver(
      (entries) => {
        const entry = entries.at(-1);
        if (entry) setInView(entry.isIntersecting);
      },
      {
        // A nested scrollport clips before a document-root margin applies.
        root: player.closest('[data-slot="scroll-area-viewport"]'),
        rootMargin: `${returnMargin}px 0px`,
      }
    );
    observer.observe(player);
    return () => observer.disconnect();
  }, [playerRef, store]);

  useEffect(
    () =>
      returning
        ? uiClock.after(returnDeadlineMs, () => setReturning(false))
        : undefined,
    [returning]
  );

  // Brings the player back into view, first putting a hidden surface on screen.
  // Passive: the surface's own scroller finishes attaching in that same commit.
  useEffect(() => {
    if (!returnRequested || surfaceVisible === false) return;
    setReturnRequested(false);
    (revealPlayer ?? scrollPlayerIntoView)(playerRef.current!);
  }, [playerRef, returnRequested, revealPlayer, surfaceVisible]);

  const playHere = useCallback(() => {
    setFloating(false);
    setReturning(true);
  }, []);

  const returnToPlayer = () => {
    playHere();
    if (surfaceVisible === false) revealSurface?.();
    setReturnRequested(true);
  };

  // Every commit while floating, so the window's controls follow playback.
  useLayoutEffect(() => {
    if (!floating || !store) return;
    store.show(owner, {
      controller,
      downloadController,
      onClose: () => {
        controller.pause();
        setFloating(false);
      },
      onReturn: returnToPlayer,
      picture: picture && {
        ...picture,
        onExpand: () => {
          picture.onExpand();
          returnToPlayer();
        },
      },
      returnLabel,
      title,
    });
  });

  useLayoutEffect(() => {
    if (!floating || !store) return undefined;
    return () => store.hide(owner);
  }, [floating, owner, store]);

  return { floating, playHere };
};
