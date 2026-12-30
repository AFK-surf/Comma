import { media_click } from "@comma/i18n/messages";
import { useCommaMessages } from "@comma/i18n/react";
import {
  type ChangeEvent,
  type CSSProperties,
  type KeyboardEvent as ReactKeyboardEvent,
  type MouseEvent as ReactMouseEvent,
  type PointerEvent as ReactPointerEvent,
  type ReactEventHandler,
  type RefCallback,
  useCallback,
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
} from "react";
import { Button as AriaButton } from "react-aria-components";
import { uiClock, type CancelUiTimer } from "../../clock";
import { cssTimeMs, motionDuration, motionEasing, spacing } from "../../tokens";
import { CheckIcon, MediaDownloadIcon, MediaExpandIcon } from "../icons";
import { Menu, MenuItem, MenuPopover, MenuTrigger } from "../menu";
import {
  detectAppKeybindingPlatform,
  type AppKeybindingPlatform,
} from "../settings-shortcut/appKeybinding";
import { cx } from "../utils";
import {
  type ChatPanelMediaDownloadController,
  ChatPanelMediaDownloadControl,
} from "./ChatPanelMediaDownloadControl";
import { MediaControlTooltip, mediaControlShortcuts } from "./MediaControlTooltip";
import {
  isMediaMuteShortcut,
  mediaVolumeLevel,
  MediaVolumeControl,
} from "./MediaVolumeControl";
import { PlayPauseIcon } from "./PlayPauseIcon";
import { useKeyboardFocusMotion } from "./useKeyboardFocusMotion";
import { usePointerPressFeedback } from "./usePointerPressFeedback";
import { usePrefersReducedMotion } from "./usePrefersReducedMotion";

const playbackRates = [0.25, 0.5, 0.75, 1, 1.25, 1.5, 1.75, 2] as const;
const maximumTransientPlayRetries = 2;
const mediaKeyboardSeekStepSeconds = 5;
const useBrowserLayoutEffect =
  typeof window === "undefined" ? useEffect : useLayoutEffect;

type MediaElement = HTMLAudioElement | HTMLVideoElement;
type MediaTone = "light" | "dark";

interface PlaybackControllerOptions {
  defaultCurrentTime?: number | undefined;
  defaultPlaying?: boolean | undefined;
  duration?: number | undefined;
  sourceKey?: string | undefined;
  /**
   * The URL the element plays. A new URL under the same `sourceKey` is the same file read again (a renewed stream): its
   * position and play state carry over instead of starting over.
   */
  src?: string | undefined;
}

export interface MediaPlaybackController {
  bindMediaElement: RefCallback<MediaElement>;
  beginScrubbing: () => void;
  currentTime: number;
  duration: number | undefined;
  endScrubbing: () => void;
  handleCanPlay: ReactEventHandler<MediaElement>;
  handleDurationChange: ReactEventHandler<MediaElement>;
  handleEmptied: ReactEventHandler<MediaElement>;
  handleEnded: ReactEventHandler<MediaElement>;
  handleError: ReactEventHandler<MediaElement>;
  handleLoadedMetadata: ReactEventHandler<MediaElement>;
  handlePause: ReactEventHandler<MediaElement>;
  handlePlay: ReactEventHandler<MediaElement>;
  handlePlaying: ReactEventHandler<MediaElement>;
  handleRateChange: ReactEventHandler<MediaElement>;
  handleTimeUpdate: ReactEventHandler<MediaElement>;
  handleWaiting: ReactEventHandler<MediaElement>;
  /** It was asked to play and was not stopped since, whether or not it has the data to. */
  isPlaying: boolean;
  /** It would play, but waits for data. */
  isWaiting: boolean;
  pause: () => void;
  playbackRate: number;
  setCurrentTime: (value: number) => void;
  setPlaybackRate: (value: number) => void;
  setVolume: (value: number) => void;
  toggleMuted: () => void;
  togglePlaying: () => void;
  volume: number;
  volumeLevel: number;
}

export interface ChatPanelMediaPlayerProps {
  controller: MediaPlaybackController;
  downloadController?: ChatPanelMediaDownloadController;
  kind: "audio" | "video";
  /** What it plays, read out in place of the kind's name. */
  label?: string | undefined;
  onExpand?: (event: ReactMouseEvent<HTMLButtonElement>) => void;
  /** There is nothing to play yet: Play shows the loading ring, and nothing takes a press. */
  pending?: boolean;
  tone?: MediaTone;
}

const clamp = (value: number, minimum: number, maximum: number) =>
  Math.min(maximum, Math.max(minimum, value));

const normalizeMediaDuration = (value: number | undefined) =>
  value !== undefined && Number.isFinite(value) && value >= 0 ? value : undefined;

export const formatMediaTime = (seconds: number | undefined) => {
  if (seconds === undefined) return "--:--";
  const safeSeconds = Number.isFinite(seconds) ? Math.max(0, seconds) : 0;
  const minutes = Math.floor(safeSeconds / 60);
  const remainingSeconds = Math.floor(safeSeconds % 60);
  return `${String(minutes).padStart(2, "0")}:${String(remainingSeconds).padStart(
    2,
    "0"
  )}`;
};

const formatPlaybackRate = (rate: number) => `${rate}x`;

export { MediaControlTooltip, mediaControlShortcuts };

export const resolveMediaFullWindowShortcut = (
  platform: AppKeybindingPlatform = detectAppKeybindingPlatform()
) => {
  const click: string = media_click();
  return platform === "macos"
    ? ({ eventModifier: "metaKey", keys: ["⌘", click] } as const)
    : ({ eventModifier: "ctrlKey", keys: ["Ctrl", click] } as const);
};

const stepPlaybackRateValue = (current: number, direction: -1 | 1) => {
  const currentIndex = playbackRates.findIndex((rate) => rate === current);
  const index =
    currentIndex >= 0
      ? currentIndex
      : playbackRates.reduce((closestIndex, rate, candidateIndex) => {
          const closestRate = playbackRates[closestIndex]!;
          return Math.abs(rate - current) < Math.abs(closestRate - current)
            ? candidateIndex
            : closestIndex;
        }, 0);
  return playbackRates[clamp(index + direction, 0, playbackRates.length - 1)]!;
};

export const useMediaPlaybackController = ({
  defaultCurrentTime = 0,
  defaultPlaying = false,
  duration: suppliedDuration,
  sourceKey,
  src,
}: PlaybackControllerOptions): MediaPlaybackController => {
  const durationFallback = normalizeMediaDuration(suppliedDuration);
  const [currentTime, setCurrentTimeState] = useState(() =>
    clamp(defaultCurrentTime, 0, durationFallback ?? Infinity)
  );
  const [duration, setDuration] = useState(durationFallback);
  const [isPlaying, setIsPlaying] = useState(defaultPlaying);
  const [isWaiting, setIsWaiting] = useState(defaultPlaying);
  const [playbackRate, setPlaybackRateState] = useState(1);
  const [volume, setVolumeState] = useState(1);
  const mediaElementRef = useRef<MediaElement | null>(null);
  const lastAudibleVolumeRef = useRef(1);
  const playRequestGenerationRef = useRef(0);
  const pendingPlayRequestRef = useRef<{
    element: MediaElement;
    generation: number;
  } | null>(null);
  const scheduledPlayRetryRef = useRef<{
    cancel: () => void;
    element: MediaElement;
  } | null>(null);
  const transientPlayRetryCountRef = useRef(0);
  const initializedMediaElementsRef = useRef(new WeakSet<MediaElement>());
  const isScrubbingRef = useRef(false);
  const resumeAfterScrubbingRef = useRef(false);
  const desiredPlayingRef = useRef(defaultPlaying);
  const playbackPhaseRef = useRef<"paused" | "playing" | "requesting">(
    defaultPlaying ? "requesting" : "paused"
  );
  const sourceKeyRef = useRef(sourceKey);
  const srcRef = useRef(src);
  /** Set from a new URL of the same source until its metadata loads: the element's reload is not a new source. */
  const swappingUrlRef = useRef(false);
  const latestStateRef = useRef({
    currentTime,
    isPlaying,
    playbackRate,
    volume,
  });

  latestStateRef.current = {
    currentTime,
    isPlaying,
    playbackRate,
    volume,
  };

  const invalidatePlayRequests = useCallback(() => {
    playRequestGenerationRef.current += 1;
    pendingPlayRequestRef.current = null;
    scheduledPlayRetryRef.current?.cancel();
    scheduledPlayRetryRef.current = null;
  }, []);

  const setPlaybackPhase = useCallback((phase: "paused" | "playing" | "requesting") => {
    playbackPhaseRef.current = phase;
    const nextIsPlaying = phase !== "paused";
    latestStateRef.current.isPlaying = nextIsPlaying;
    setIsPlaying(nextIsPlaying);
    // Playing may still be waiting: only the element's own word ends that.
    if (phase !== "playing") setIsWaiting(phase === "requesting");
  }, []);

  const requestPlay = useCallback(
    function attemptPlay(element: MediaElement) {
      if (
        mediaElementRef.current !== element ||
        !desiredPlayingRef.current ||
        pendingPlayRequestRef.current?.element === element ||
        scheduledPlayRetryRef.current?.element === element
      ) {
        return;
      }

      const requestGeneration = playRequestGenerationRef.current + 1;
      playRequestGenerationRef.current = requestGeneration;
      pendingPlayRequestRef.current = {
        element,
        generation: requestGeneration,
      };

      let playRequest: Promise<void> | undefined;
      try {
        playRequest = element.play();
      } catch {
        pendingPlayRequestRef.current = null;
        if (
          playRequestGenerationRef.current === requestGeneration &&
          mediaElementRef.current === element
        ) {
          desiredPlayingRef.current = false;
          setPlaybackPhase("paused");
        }
        return;
      }

      void Promise.resolve(playRequest)
        .then(() => {
          if (pendingPlayRequestRef.current?.generation === requestGeneration) {
            pendingPlayRequestRef.current = null;
          }
          if (mediaElementRef.current !== element) {
            element.pause();
            return;
          }
          if (!desiredPlayingRef.current) {
            element.pause();
            return;
          }
          if (playRequestGenerationRef.current === requestGeneration) {
            transientPlayRetryCountRef.current = 0;
            setPlaybackPhase("playing");
            setIsWaiting(false);
          }
        })
        .catch((error: unknown) => {
          if (pendingPlayRequestRef.current?.generation === requestGeneration) {
            pendingPlayRequestRef.current = null;
          }
          if (
            playRequestGenerationRef.current !== requestGeneration ||
            mediaElementRef.current !== element
          ) {
            return;
          }
          if (
            desiredPlayingRef.current &&
            error instanceof DOMException &&
            error.name === "AbortError"
          ) {
            setPlaybackPhase("requesting");
            if (transientPlayRetryCountRef.current >= maximumTransientPlayRetries) {
              desiredPlayingRef.current = false;
              setPlaybackPhase("paused");
              return;
            }

            transientPlayRetryCountRef.current += 1;
            const retryGeneration = playRequestGenerationRef.current;
            const retry = () => {
              scheduledPlayRetryRef.current = null;
              if (
                playRequestGenerationRef.current !== retryGeneration ||
                mediaElementRef.current !== element ||
                !desiredPlayingRef.current ||
                !element.paused
              ) {
                return;
              }
              attemptPlay(element);
            };
            scheduledPlayRetryRef.current = {
              cancel: uiClock.after(0, retry),
              element,
            };
            return;
          }
          desiredPlayingRef.current = false;
          setPlaybackPhase("paused");
        });
    },
    [setPlaybackPhase]
  );

  const bindMediaElement = useCallback<RefCallback<MediaElement>>(
    (element) => {
      if (!element) return;

      const previousElement = mediaElementRef.current;
      if (previousElement === element) return;

      invalidatePlayRequests();
      mediaElementRef.current = element;
      const latest = latestStateRef.current;
      const handoffTime =
        previousElement &&
        initializedMediaElementsRef.current.has(previousElement) &&
        Number.isFinite(previousElement.currentTime)
          ? previousElement.currentTime
          : latest.currentTime;
      try {
        element.currentTime = handoffTime;
      } catch {
        // A newly mounted media element applies the handoff seek after metadata.
      }
      latest.currentTime = handoffTime;
      element.playbackRate = latest.playbackRate;
      element.volume = latest.volume;
      if (previousElement && previousElement !== element && !previousElement.paused) {
        previousElement.pause();
      }
      if (desiredPlayingRef.current) {
        transientPlayRetryCountRef.current = 0;
        setPlaybackPhase("requesting");
        requestPlay(element);
      }

      return () => {
        if (mediaElementRef.current !== element) return;
        if (
          initializedMediaElementsRef.current.has(element) &&
          Number.isFinite(element.currentTime)
        ) {
          latestStateRef.current.currentTime = element.currentTime;
        }
        mediaElementRef.current = null;
        invalidatePlayRequests();
        if (!element.paused) element.pause();
      };
    },
    [invalidatePlayRequests, requestPlay, setPlaybackPhase]
  );

  const setCurrentTime = useCallback(
    (value: number) => {
      if (duration === undefined) return;
      const nextValue = clamp(value, 0, duration);
      latestStateRef.current.currentTime = nextValue;
      setCurrentTimeState(nextValue);
      if (mediaElementRef.current) {
        mediaElementRef.current.currentTime = nextValue;
      }
    },
    [duration]
  );

  const pausePlayback = useCallback(
    (element = mediaElementRef.current) => {
      desiredPlayingRef.current = false;
      invalidatePlayRequests();
      setPlaybackPhase("paused");
      element?.pause();
    },
    [invalidatePlayRequests, setPlaybackPhase]
  );

  const pause = useCallback(() => pausePlayback(), [pausePlayback]);

  const beginScrubbing = useCallback(() => {
    if (isScrubbingRef.current) return;

    isScrubbingRef.current = true;
    resumeAfterScrubbingRef.current = desiredPlayingRef.current;
    if (!resumeAfterScrubbingRef.current) return;

    pausePlayback();
  }, [pausePlayback]);

  const endScrubbing = useCallback(() => {
    if (!isScrubbingRef.current) return;

    isScrubbingRef.current = false;
    const shouldResume = resumeAfterScrubbingRef.current;
    resumeAfterScrubbingRef.current = false;
    if (!shouldResume) return;

    desiredPlayingRef.current = true;
    transientPlayRetryCountRef.current = 0;
    setPlaybackPhase("requesting");
    const element = mediaElementRef.current;
    if (element) requestPlay(element);
  }, [requestPlay, setPlaybackPhase]);

  const resetForSource = useCallback(
    (element: MediaElement | null = mediaElementRef.current) => {
      isScrubbingRef.current = false;
      resumeAfterScrubbingRef.current = false;
      invalidatePlayRequests();
      desiredPlayingRef.current = false;
      setPlaybackPhase("paused");
      latestStateRef.current.currentTime = 0;
      latestStateRef.current.playbackRate = 1;
      setCurrentTimeState(0);
      setDuration(durationFallback);
      setPlaybackRateState(1);

      if (!element) return;
      element.pause();
      try {
        element.currentTime = 0;
      } catch {
        // A source can be between native load phases and reject a seek to zero.
      }
      element.playbackRate = 1;
    },
    [durationFallback, invalidatePlayRequests, setPlaybackPhase]
  );

  useBrowserLayoutEffect(() => {
    const urlChanged = !Object.is(srcRef.current, src);
    srcRef.current = src;
    if (Object.is(sourceKeyRef.current, sourceKey)) {
      if (urlChanged) swappingUrlRef.current = true;
      return;
    }
    sourceKeyRef.current = sourceKey;
    swappingUrlRef.current = false;
    resetForSource();
  }, [resetForSource, sourceKey, src]);

  const setPlaybackRate = useCallback((value: number) => {
    setPlaybackRateState(value);
    latestStateRef.current.playbackRate = value;
    if (mediaElementRef.current) {
      mediaElementRef.current.playbackRate = value;
    }
  }, []);

  const setVolume = useCallback((value: number) => {
    const nextVolume = clamp(value, 0, 1);
    if (nextVolume > 0) lastAudibleVolumeRef.current = nextVolume;
    latestStateRef.current.volume = nextVolume;
    setVolumeState(nextVolume);
    if (mediaElementRef.current) {
      mediaElementRef.current.volume = nextVolume;
    }
  }, []);

  const toggleMuted = useCallback(() => {
    const currentVolume = latestStateRef.current.volume;
    if (currentVolume > 0) lastAudibleVolumeRef.current = currentVolume;
    const nextVolume =
      currentVolume > 0 ? 0 : clamp(lastAudibleVolumeRef.current || 1, 0, 1);
    latestStateRef.current.volume = nextVolume;
    setVolumeState(nextVolume);
    if (mediaElementRef.current) {
      mediaElementRef.current.volume = nextVolume;
    }
  }, []);

  const togglePlaying = useCallback(() => {
    const element = mediaElementRef.current;
    if (!element) return;

    if (playbackPhaseRef.current !== "paused") {
      pausePlayback(element);
      return;
    }

    if (element.ended || (duration !== undefined && element.currentTime >= duration)) {
      element.currentTime = 0;
      latestStateRef.current.currentTime = 0;
      setCurrentTimeState(0);
    }
    desiredPlayingRef.current = true;
    transientPlayRetryCountRef.current = 0;
    setPlaybackPhase("requesting");
    requestPlay(element);
  }, [duration, pausePlayback, requestPlay, setPlaybackPhase]);

  const retryDesiredPlayback = (element: MediaElement) => {
    if (
      element !== mediaElementRef.current ||
      !desiredPlayingRef.current ||
      !element.paused ||
      pendingPlayRequestRef.current?.element === element
    ) {
      return;
    }
    setPlaybackPhase("requesting");
    requestPlay(element);
  };

  return {
    bindMediaElement,
    beginScrubbing,
    currentTime,
    duration,
    endScrubbing,
    handleCanPlay: (event) => {
      retryDesiredPlayback(event.currentTarget);
    },
    handleDurationChange: (event) => {
      const nextDuration = normalizeMediaDuration(event.currentTarget.duration);
      if (
        event.currentTarget === mediaElementRef.current &&
        nextDuration !== undefined
      ) {
        setDuration(nextDuration);
      }
    },
    handleEmptied: (event) => {
      if (event.currentTarget !== mediaElementRef.current) return;
      if (swappingUrlRef.current) return;
      if (!initializedMediaElementsRef.current.has(event.currentTarget)) return;
      initializedMediaElementsRef.current.delete(event.currentTarget);
      resetForSource(event.currentTarget);
    },
    handleEnded: (event) => {
      if (event.currentTarget !== mediaElementRef.current) return;
      isScrubbingRef.current = false;
      resumeAfterScrubbingRef.current = false;
      invalidatePlayRequests();
      desiredPlayingRef.current = false;
      const endedAt =
        normalizeMediaDuration(event.currentTarget.duration) ??
        duration ??
        event.currentTarget.currentTime;
      latestStateRef.current.currentTime = endedAt;
      setCurrentTimeState(endedAt);
      setPlaybackPhase("paused");
    },
    handleError: (event) => {
      // Nothing more comes from it: it neither plays nor waits.
      if (event.currentTarget === mediaElementRef.current)
        pausePlayback(event.currentTarget);
    },
    handleLoadedMetadata: (event) => {
      const element = event.currentTarget;
      if (element !== mediaElementRef.current) return;

      initializedMediaElementsRef.current.add(element);
      const metadataDuration = normalizeMediaDuration(element.duration);
      if (metadataDuration !== undefined) setDuration(metadataDuration);
      const maximumTime = metadataDuration ?? duration ?? Infinity;
      const handoffTime = clamp(latestStateRef.current.currentTime, 0, maximumTime);
      if (Math.abs(element.currentTime - handoffTime) > 0.05) {
        try {
          element.currentTime = handoffTime;
        } catch {
          // The native player will retain its current position if seeking is unavailable.
        }
      }
      latestStateRef.current.currentTime = handoffTime;
      setCurrentTimeState(handoffTime);
      swappingUrlRef.current = false;
      retryDesiredPlayback(element);
    },
    handlePause: (event) => {
      if (event.currentTarget !== mediaElementRef.current) return;
      if (
        desiredPlayingRef.current &&
        (event.currentTarget.readyState === 0 ||
          playbackPhaseRef.current === "requesting" ||
          pendingPlayRequestRef.current?.element === event.currentTarget)
      ) {
        setPlaybackPhase("requesting");
        return;
      }
      desiredPlayingRef.current = false;
      invalidatePlayRequests();
      setPlaybackPhase("paused");
    },
    handlePlay: (event) => {
      if (event.currentTarget !== mediaElementRef.current) return;
      initializedMediaElementsRef.current.add(event.currentTarget);
      if (!desiredPlayingRef.current) {
        event.currentTarget.pause();
        return;
      }
      setPlaybackPhase("playing");
    },
    handlePlaying: (event) => {
      if (event.currentTarget === mediaElementRef.current) setIsWaiting(false);
    },
    handleRateChange: (event) => {
      if (event.currentTarget !== mediaElementRef.current) return;
      const nextPlaybackRate = event.currentTarget.playbackRate;
      if (!Number.isFinite(nextPlaybackRate) || nextPlaybackRate <= 0) return;
      latestStateRef.current.playbackRate = nextPlaybackRate;
      setPlaybackRateState(nextPlaybackRate);
    },
    handleTimeUpdate: (event) => {
      // A reloading URL reports its start; the position it resumes from is applied once its metadata loads.
      if (swappingUrlRef.current) return;
      if (event.currentTarget === mediaElementRef.current) {
        initializedMediaElementsRef.current.add(event.currentTarget);
        latestStateRef.current.currentTime = event.currentTarget.currentTime;
        setCurrentTimeState(event.currentTarget.currentTime);
      }
    },
    handleWaiting: (event) => {
      if (event.currentTarget !== mediaElementRef.current) return;
      if (desiredPlayingRef.current) setIsWaiting(true);
    },
    isPlaying,
    isWaiting,
    pause,
    playbackRate,
    setCurrentTime,
    setPlaybackRate,
    setVolume,
    toggleMuted,
    togglePlaying,
    volume,
    volumeLevel: mediaVolumeLevel(volume),
  };
};

const useInstantInteractionMotion = () => {
  const [instant, setInstant] = useState(false);
  const animationFramesRef = useRef<CancelUiTimer[]>([]);

  useEffect(
    () => () => {
      for (const frame of animationFramesRef.current) frame();
    },
    []
  );

  const run = useCallback((withoutMotion: boolean, action: () => void) => {
    for (const frame of animationFramesRef.current) frame();
    animationFramesRef.current = [];
    setInstant(withoutMotion);
    action();
    if (!withoutMotion) return;

    const firstFrame = uiClock.frame(() => {
      const secondFrame = uiClock.frame(() => setInstant(false));
      animationFramesRef.current = [secondFrame];
    });
    animationFramesRef.current = [firstFrame];
  }, []);

  return { instant, run };
};

const PlaybackRateValue = ({ animate, rate }: { animate: boolean; rate: number }) => {
  const label = formatPlaybackRate(rate);
  const prefersReducedMotion = usePrefersReducedMotion();
  const valueRef = useRef<HTMLSpanElement | null>(null);
  const previousRateRef = useRef(rate);
  const activeAnimationRef = useRef<Animation | null>(null);

  useEffect(
    () => () => {
      activeAnimationRef.current?.cancel();
    },
    []
  );

  useBrowserLayoutEffect(() => {
    const rateChanged = previousRateRef.current !== rate;
    previousRateRef.current = rate;

    const element = valueRef.current;
    if (!element) return;

    const activeAnimation = activeAnimationRef.current;
    if (!animate || prefersReducedMotion || typeof element.animate !== "function") {
      activeAnimation?.cancel();
      activeAnimationRef.current = null;
      return;
    }
    if (!rateChanged) return;
    if (
      activeAnimation &&
      activeAnimation.playState !== "finished" &&
      activeAnimation.playState !== "idle"
    ) {
      return;
    }

    const styles = getComputedStyle(element);
    const duration = cssTimeMs(
      styles.getPropertyValue("--motion-duration-state-change")
    );
    const easing =
      styles.getPropertyValue("--icon-swap-ease").trim() ||
      motionEasing.generatedMediaSwap;
    const animation = element.animate(
      [
        {
          opacity: 0,
          transform: `translateY(${styles
            .getPropertyValue("--spacing-xs")
            .trim()}) scale(${styles
            .getPropertyValue("--motion-scale-pressed")
            .trim()})`,
        },
        { opacity: 1, transform: "translateY(0) scale(1)" },
      ],
      {
        duration: Number.isFinite(duration) ? duration : motionDuration.stateChange,
        easing,
        fill: "both",
      }
    );
    activeAnimationRef.current = animation;
    void animation.finished
      .then(() => {
        if (activeAnimationRef.current !== animation) return;
        animation.cancel();
        activeAnimationRef.current = null;
      })
      .catch(() => undefined);
  }, [animate, prefersReducedMotion, rate]);

  return (
    <span aria-hidden="true" className="chat-panel-media-speed-value" ref={valueRef}>
      {Array.from(label).map((character, index) => (
        <span className="chat-panel-media-speed-digit" key={`${character}-${index}`}>
          {character}
        </span>
      ))}
    </span>
  );
};

const controlBaseClassName =
  "chat-panel-media-control inline-flex h-3xl shrink-0 items-center justify-center border-0 p-xxs outline-none";
export const mediaControlClassName = `${controlBaseClassName} min-w-3xl focus-visible:shadow-focus-gray-shadow-xs`;

export const ChatPanelMediaPlayer = ({
  controller,
  downloadController,
  kind,
  label,
  onExpand,
  pending = false,
  tone = "light",
}: ChatPanelMediaPlayerProps) => {
  const messages = useCommaMessages();
  const { instant, run } = useInstantInteractionMotion();
  const { beginScrubbing, endScrubbing } = controller;
  const keyboardFocusMotion = useKeyboardFocusMotion();
  const buttonPressFeedback = usePointerPressFeedback<HTMLButtonElement>();
  const [animateSpeedChange, setAnimateSpeedChange] = useState(false);
  const [rateMenuOpen, setRateMenuOpen] = useState(false);
  const [ratePopoverPresent, setRatePopoverPresent] = useState(false);
  const [rateMenuInstantMotion, setRateMenuInstantMotion] = useState(false);
  const [volumePopoverOpen, setVolumePopoverOpen] = useState(false);
  const progressElementRef = useRef<HTMLInputElement | null>(null);
  const progressRootElementRef = useRef<HTMLSpanElement | null>(null);
  const progressVisualElementRef = useRef<HTMLSpanElement | null>(null);
  const progressDragPointerIdRef = useRef<number | null>(null);
  const progressHoverFrameRef = useRef<CancelUiTimer | null>(null);
  const rateInputWasKeyboardRef = useRef(false);
  const rateMenuOpenPendingRef = useRef(false);
  const ratePointerPressActiveRef = useRef(false);
  const controlsPinned = rateMenuOpen || ratePopoverPresent || volumePopoverOpen;
  const progress =
    controller.duration !== undefined && controller.duration > 0
      ? clamp((controller.currentTime / controller.duration) * 100, 0, 100)
      : 0;
  const progressStyle = {
    "--chat-panel-media-progress": `${progress}%`,
  } as CSSProperties;
  const fullWindowShortcut = resolveMediaFullWindowShortcut();
  const audio = kind === "audio";
  const item = audio ? messages.media_audio_name() : messages.media_video_name();
  const progressLabel = messages.media_progress_of({
    current: formatMediaTime(controller.currentTime),
    total: formatMediaTime(controller.duration),
  });

  useEffect(
    () => () => {
      if (progressHoverFrameRef.current !== null) {
        progressHoverFrameRef.current();
      }
      if (progressDragPointerIdRef.current !== null) {
        progressDragPointerIdRef.current = null;
        endScrubbing();
      }
    },
    [endScrubbing]
  );

  const handleProgressChange = (event: ChangeEvent<HTMLInputElement>) => {
    controller.setCurrentTime(Number(event.currentTarget.value));
  };

  const handleProgressKeyDown = (event: ReactKeyboardEvent<HTMLInputElement>) => {
    const direction =
      event.key === "ArrowRight" || event.key === "ArrowUp"
        ? 1
        : event.key === "ArrowLeft" || event.key === "ArrowDown"
          ? -1
          : 0;
    if (direction === 0) return;

    event.preventDefault();
    controller.setCurrentTime(
      controller.currentTime + direction * mediaKeyboardSeekStepSeconds
    );
  };

  const handlePlayerKeyDown = (event: ReactKeyboardEvent<HTMLFieldSetElement>) => {
    if (event.defaultPrevented || event.repeat) return;
    if (event.metaKey || event.ctrlKey || event.altKey) return;

    const key = event.key;
    const target = event.target;
    const targetElement = target instanceof HTMLElement ? target : null;

    if (isMediaMuteShortcut(event)) {
      event.preventDefault();
      run(true, controller.toggleMuted);
      return;
    }

    if (key === "<" || key === ",") {
      event.preventDefault();
      run(true, () =>
        controller.setPlaybackRate(stepPlaybackRateValue(controller.playbackRate, -1))
      );
      return;
    }

    if (key === ">" || key === ".") {
      event.preventDefault();
      run(true, () =>
        controller.setPlaybackRate(stepPlaybackRateValue(controller.playbackRate, 1))
      );
      return;
    }

    if (key !== " " && key !== "Spacebar") return;
    if (targetElement?.closest("button")) return;

    event.preventDefault();
    run(true, controller.togglePlaying);
  };

  const clearProgressHoverIndicator = useCallback(() => {
    if (progressHoverFrameRef.current !== null) {
      progressHoverFrameRef.current();
      progressHoverFrameRef.current = null;
    }
    progressElementRef.current?.removeAttribute("data-hover-indicator");
    progressRootElementRef.current?.removeAttribute("data-hover-indicator");
  }, []);

  const beginProgressDrag = useCallback(
    (event: ReactPointerEvent<HTMLInputElement>) => {
      if (!event.isPrimary || event.button !== 0) return;

      clearProgressHoverIndicator();
      if (progressDragPointerIdRef.current !== null) return;

      progressDragPointerIdRef.current = event.pointerId;
      try {
        event.currentTarget.setPointerCapture(event.pointerId);
      } catch {
        // Native range inputs can provide implicit pointer capture instead.
      }
      beginScrubbing();
    },
    [beginScrubbing, clearProgressHoverIndicator]
  );

  const endProgressDrag = useCallback(
    (event: ReactPointerEvent<HTMLInputElement>) => {
      if (progressDragPointerIdRef.current !== event.pointerId) return;

      progressDragPointerIdRef.current = null;
      endScrubbing();
    },
    [endScrubbing]
  );

  const ratePopoverPresenceRef = useCallback((element: HTMLDivElement | null) => {
    setRatePopoverPresent(element !== null);
  }, []);

  const handleRateMenuOpenChange = (isOpen: boolean) => {
    if (isOpen && ratePointerPressActiveRef.current) {
      rateMenuOpenPendingRef.current = true;
      return;
    }
    rateMenuOpenPendingRef.current = false;
    setRateMenuOpen(isOpen);
  };

  const cancelPendingRateMenuOpen = () => {
    rateMenuOpenPendingRef.current = false;
    ratePointerPressActiveRef.current = false;
  };

  const handleProgressPointerMove = useCallback(
    (event: ReactPointerEvent<HTMLInputElement>) => {
      if (event.pointerType !== "mouse") return;

      const element = event.currentTarget;
      const progressRoot = progressRootElementRef.current;
      const visualTrack = progressVisualElementRef.current;
      const bounds =
        visualTrack?.getBoundingClientRect() ?? element.getBoundingClientRect();
      if (bounds.width <= 0) return;
      const hoverPosition = clamp(
        ((event.clientX - bounds.left) / bounds.width) * 100,
        0,
        100
      );

      if (progressHoverFrameRef.current !== null) {
        progressHoverFrameRef.current();
      }
      progressHoverFrameRef.current = uiClock.frame(() => {
        progressRoot?.style.setProperty(
          "--chat-panel-media-hover-position",
          `${hoverPosition}%`
        );
        element.dataset.hoverIndicator = "true";
        if (progressRoot) progressRoot.dataset.hoverIndicator = "true";
        progressHoverFrameRef.current = null;
      });
    },
    []
  );

  const handleProgressPointerUp = useCallback(
    (event: ReactPointerEvent<HTMLInputElement>) => {
      if (event.pointerType === "mouse" && event.currentTarget.matches(":hover")) {
        handleProgressPointerMove(event);
      } else {
        clearProgressHoverIndicator();
      }
      endProgressDrag(event);
    },
    [clearProgressHoverIndicator, endProgressDrag, handleProgressPointerMove]
  );

  const handleProgressPointerCancel = useCallback(
    (event: ReactPointerEvent<HTMLInputElement>) => {
      if (progressDragPointerIdRef.current !== event.pointerId) return;

      clearProgressHoverIndicator();
      endProgressDrag(event);
    },
    [clearProgressHoverIndicator, endProgressDrag]
  );

  return (
    // oxlint-disable-next-line jsx-a11y/no-noninteractive-element-interactions -- Shortcut keys bubble from focusable controls inside this playback group.
    <fieldset
      aria-busy={pending || undefined}
      aria-label={
        label ??
        (audio ? messages.media_audio_controls() : messages.media_video_controls())
      }
      className="chat-panel-media-player @container"
      data-controls-pinned={controlsPinned ? "true" : "false"}
      data-instant-motion={instant ? "true" : "false"}
      data-kind={kind}
      data-playing={controller.isPlaying ? "true" : "false"}
      data-rate-popover-present={ratePopoverPresent ? "true" : "false"}
      data-tone={tone}
      disabled={pending}
      {...keyboardFocusMotion}
      onKeyDown={handlePlayerKeyDown}
    >
      <div
        className={cx(
          "chat-panel-media-controls @max-xs:px-md",
          kind === "audio" ? "@max-xs:gap-md" : "@max-xs:gap-xs"
        )}
      >
        <MediaControlTooltip
          content={
            controller.isPlaying
              ? messages.whiteboard_video_pause()
              : messages.whiteboard_video_play()
          }
          shortcut={mediaControlShortcuts.play}
        >
          <button
            aria-busy={pending || undefined}
            aria-keyshortcuts="Space"
            aria-label={
              controller.isPlaying
                ? messages.media_pause_item({ item })
                : messages.media_play_item({ item })
            }
            className={mediaControlClassName}
            {...buttonPressFeedback}
            onClick={(event) =>
              run(event.detail === 0, () => controller.togglePlaying())
            }
            type="button"
          >
            <PlayPauseIcon
              isPlaying={controller.isPlaying}
              isWaiting={controller.isWaiting}
              pending={pending}
            />
          </button>
        </MediaControlTooltip>
        <MediaVolumeControl
          buttonClassName={mediaControlClassName}
          labels={{
            muted: messages.media_muted_change_volume(),
            mute: messages.onboarding_sound_mute(),
            popover: audio
              ? messages.media_audio_volume_controls()
              : messages.media_video_volume_controls(),
            slider: audio
              ? messages.media_audio_volume()
              : messages.media_video_volume(),
            unmute: messages.onboarding_sound_unmute(),
            volume: (percent) => messages.media_volume({ value: String(percent) }),
          }}
          onOpenChange={setVolumePopoverOpen}
          onToggleMuted={controller.toggleMuted}
          onVolumeChange={controller.setVolume}
          open={volumePopoverOpen}
          runInteraction={run}
          tone={tone}
          volume={controller.volume}
        />
        <time className="chat-panel-media-time">
          {formatMediaTime(controller.currentTime)}
        </time>
        <span
          className="chat-panel-media-progress-root @max-xxs:min-w-3xl"
          ref={progressRootElementRef}
          style={progressStyle}
        >
          <span
            aria-hidden="true"
            className="chat-panel-media-progress-visual"
            ref={progressVisualElementRef}
          >
            <span className="chat-panel-media-progress-surface">
              <span className="chat-panel-media-progress-fill" />
              <span className="chat-panel-media-progress-hover-indicator" />
            </span>
            <span className="chat-panel-media-progress-thumb" />
          </span>
          <input
            aria-label={
              audio ? messages.media_audio_position() : messages.media_video_position()
            }
            aria-valuetext={progressLabel}
            className="chat-panel-media-progress"
            data-no-press-feedback
            disabled={controller.duration === undefined || controller.duration <= 0}
            max={controller.duration ?? 0}
            min={0}
            onChange={handleProgressChange}
            onKeyDown={handleProgressKeyDown}
            onLostPointerCapture={handleProgressPointerCancel}
            onPointerCancel={handleProgressPointerCancel}
            onPointerDown={beginProgressDrag}
            onPointerEnter={handleProgressPointerMove}
            onPointerLeave={clearProgressHoverIndicator}
            onPointerMove={handleProgressPointerMove}
            onPointerUp={handleProgressPointerUp}
            ref={progressElementRef}
            step="any"
            type="range"
            value={controller.currentTime}
          />
        </span>
        <time className="chat-panel-media-time">
          {formatMediaTime(controller.duration)}
        </time>
        <MediaControlTooltip
          composite
          content={messages.whiteboard_video_speed()}
          shortcut={mediaControlShortcuts.playbackSpeed}
        >
          <MenuTrigger isOpen={rateMenuOpen} onOpenChange={handleRateMenuOpenChange}>
            <AriaButton
              aria-keyshortcuts="Comma Period"
              aria-label={`${messages.whiteboard_video_speed()} ${formatPlaybackRate(controller.playbackRate)}`}
              className={cx(
                controlBaseClassName,
                "chat-panel-media-speed-control w-6xl min-w-6xl",
                !ratePopoverPresent && "@max-xs:hidden @max-xs:focus:inline-flex"
              )}
              {...buttonPressFeedback}
              onPointerCancelCapture={cancelPendingRateMenuOpen}
              onPointerDownCapture={(event) => {
                if (!event.isPrimary || event.button !== 0) return;
                ratePointerPressActiveRef.current = event.pointerType !== "touch";
              }}
              onPress={() => {
                ratePointerPressActiveRef.current = false;
                if (!rateMenuOpenPendingRef.current) return;
                rateMenuOpenPendingRef.current = false;
                setRateMenuOpen(true);
              }}
              onPressEnd={(event) => {
                if (event.pointerType === "touch" || event.pointerType === "keyboard") {
                  return;
                }
                queueMicrotask(() => {
                  if (ratePointerPressActiveRef.current) cancelPendingRateMenuOpen();
                });
              }}
              onPressStart={(event) => {
                rateInputWasKeyboardRef.current = event.pointerType === "keyboard";
                setRateMenuInstantMotion(event.pointerType === "keyboard");
              }}
            >
              <PlaybackRateValue
                animate={animateSpeedChange}
                rate={controller.playbackRate}
              />
            </AriaButton>
            <MenuPopover
              className={cx(
                "chat-panel-media-rate-popover",
                rateMenuInstantMotion && "is-instant"
              )}
              offset={-spacing["3xl"]}
              placement="top"
            >
              <div
                onKeyDownCapture={() => {
                  rateInputWasKeyboardRef.current = true;
                  setRateMenuInstantMotion(true);
                }}
                onPointerDownCapture={() => {
                  rateInputWasKeyboardRef.current = false;
                  setRateMenuInstantMotion(false);
                }}
                ref={ratePopoverPresenceRef}
              >
                <Menu
                  aria-label={messages.whiteboard_video_speed()}
                  className="chat-panel-media-rate-menu text-xs"
                  disallowEmptySelection
                  onAction={(key) => {
                    const rate = Number(key);
                    setAnimateSpeedChange(!rateInputWasKeyboardRef.current);
                    run(rateInputWasKeyboardRef.current, () =>
                      controller.setPlaybackRate(rate)
                    );
                    rateInputWasKeyboardRef.current = false;
                  }}
                  selectedKeys={[String(controller.playbackRate)]}
                  selectionMode="single"
                >
                  {playbackRates.map((rate) => (
                    <MenuItem
                      id={String(rate)}
                      key={rate}
                      shortcut={
                        controller.playbackRate === rate ? (
                          <CheckIcon className="size-2xl" />
                        ) : undefined
                      }
                    >
                      {formatPlaybackRate(rate)}
                    </MenuItem>
                  ))}
                </Menu>
              </div>
            </MenuPopover>
          </MenuTrigger>
        </MediaControlTooltip>
        {downloadController ? (
          <ChatPanelMediaDownloadControl
            buttonClassName={mediaControlClassName}
            controller={downloadController}
            // Its glyph fills its box more than the ones beside it in a sound's bar.
            icon={
              <MediaDownloadIcon
                className={kind === "audio" ? "size-4.5" : "size-2xl"}
              />
            }
            kind={kind}
          />
        ) : null}
        {onExpand ? (
          <MediaControlTooltip
            content={messages.ui_video_picture_in_picture_full_window()}
            shortcut={fullWindowShortcut.keys}
          >
            <button
              aria-label={messages.ui_video_picture_in_picture_full_window()}
              className={mediaControlClassName}
              data-slot="chat-panel-video-expand"
              {...buttonPressFeedback}
              onClick={onExpand}
              type="button"
            >
              <MediaExpandIcon className="size-2xl" />
            </button>
          </MediaControlTooltip>
        ) : null}
      </div>
    </fieldset>
  );
};
