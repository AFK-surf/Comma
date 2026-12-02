import {
  useCallback,
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
  type PointerEvent as ReactPointerEvent,
  type RefObject,
} from "react";
import { uiClock } from "../../../clock";
import type { ForwardedAiInputProps } from "../types";

export type VoiceRecordingPhase = "idle" | "recording" | "transcribing";

/** Holding the microphone or Ctrl+D at least this long finishes on release; a shorter press toggles hands-free recording. */
export const VOICE_HOLD_THRESHOLD_MS = 350;

export interface VoiceRecordingOptions extends ForwardedAiInputProps<
  "onVoiceCancel" | "onVoiceConfirm" | "onVoicePress" | "voicePending" | "voicePhase"
> {
  disabled: boolean;
  /** Where focus falls back when the recording ends with no voice control left. */
  promptRef: RefObject<HTMLElement | null>;
  readOnly: boolean;
  showVoiceButton: boolean;
  submitPending: boolean;
}

export type VoiceRecording = ReturnType<typeof useVoiceRecording>;

/**
 * One dictation from the composer's voice control: its phase (`idle`,
 * `recording`, `transcribing`), click-or-hold gesture handling, running
 * duration, and where focus goes once it finishes or is cancelled.
 *
 * When `voicePhase` is supplied by the host, it is the single source of truth
 * (so conversation switches, socket failures and max-duration auto-transcribe
 * always keep the UI in sync). When omitted (Storybook / standalone tests),
 * the hook manages its own phase internally.
 */
export function useVoiceRecording({
  disabled,
  onVoiceCancel,
  onVoiceConfirm,
  onVoicePress,
  promptRef,
  readOnly,
  showVoiceButton,
  submitPending,
  voicePending = false,
  voicePhase: controlledPhase,
}: VoiceRecordingOptions) {
  const isControlled = controlledPhase !== undefined;
  const [uncontrolledPhase, setUncontrolledPhase] =
    useState<VoiceRecordingPhase>("idle");
  const voicePhase = isControlled ? controlledPhase : uncontrolledPhase;
  const [voiceDuration, setVoiceDuration] = useState(0);
  const voiceDurationRef = useRef(0);
  const voicePhaseRef = useRef<VoiceRecordingPhase>(voicePhase);
  voicePhaseRef.current = voicePhase;
  const prevControlledPhaseRef = useRef<VoiceRecordingPhase | undefined>(
    controlledPhase
  );
  const confirmTokenRef = useRef(0);
  const shouldRestoreVoiceFocusRef = useRef(false);
  const voiceTriggerRef = useRef<HTMLButtonElement>(null);
  const suppressNextPressRef = useRef(false);
  const releaseCleanupRef = useRef<(() => void) | null>(null);

  const isVoiceRecording = voicePhase === "recording";
  const isVoicePending = isVoiceRecording && voicePending;
  const isVoiceTranscribing = voicePhase === "transcribing";
  const isVoiceBusy = voicePhase !== "idle";
  const voiceInputAvailable =
    showVoiceButton && !disabled && !readOnly && !submitPending;
  const canStartVoiceRecording = voiceInputAvailable && voicePhase === "idle";

  const clearReleaseListeners = useCallback(() => {
    releaseCleanupRef.current?.();
    releaseCleanupRef.current = null;
  }, []);

  const resetVoiceRecording = useCallback(
    (restoreFocus: boolean) => {
      if (voicePhaseRef.current === "idle") return false;
      clearReleaseListeners();
      suppressNextPressRef.current = false;
      confirmTokenRef.current += 1;
      shouldRestoreVoiceFocusRef.current = restoreFocus;
      if (!isControlled) {
        voicePhaseRef.current = "idle";
        setUncontrolledPhase("idle");
      }
      voiceDurationRef.current = 0;
      setVoiceDuration(0);
      return true;
    },
    [clearReleaseListeners, isControlled]
  );

  // When a controlled host moves back to idle (e.g. scope switch or mid-stream
  // failure), drop any active hold listeners and zero the timer.
  useLayoutEffect(() => {
    const prev = prevControlledPhaseRef.current;
    prevControlledPhaseRef.current = controlledPhase;
    if (!isControlled) return;
    if (controlledPhase === "idle" && prev !== undefined && prev !== "idle") {
      clearReleaseListeners();
      suppressNextPressRef.current = false;
      voiceDurationRef.current = 0;
      setVoiceDuration(0);
    }
  }, [clearReleaseListeners, controlledPhase, isControlled]);

  const confirmVoiceRecording = useCallback(() => {
    if (voicePhaseRef.current !== "recording") return;
    clearReleaseListeners();
    const durationSeconds = voiceDurationRef.current;
    const token = confirmTokenRef.current + 1;
    confirmTokenRef.current = token;
    const outcome = onVoiceConfirm?.(durationSeconds);
    if (isControlled) {
      shouldRestoreVoiceFocusRef.current = true;
      return;
    }
    if (outcome && typeof (outcome as Promise<unknown>).then === "function") {
      voicePhaseRef.current = "transcribing";
      setUncontrolledPhase("transcribing");
      (outcome as Promise<unknown>)
        .catch(() => undefined)
        .finally(() => {
          if (confirmTokenRef.current !== token) return;
          voicePhaseRef.current = "idle";
          shouldRestoreVoiceFocusRef.current = true;
          setUncontrolledPhase("idle");
          voiceDurationRef.current = 0;
          setVoiceDuration(0);
        });
      return;
    }
    voicePhaseRef.current = "idle";
    shouldRestoreVoiceFocusRef.current = true;
    setUncontrolledPhase("idle");
    voiceDurationRef.current = 0;
    setVoiceDuration(0);
  }, [clearReleaseListeners, isControlled, onVoiceConfirm]);

  const startVoiceRecording = useCallback(() => {
    if (!canStartVoiceRecording || voicePhaseRef.current !== "idle") return false;
    confirmTokenRef.current += 1;
    voiceDurationRef.current = 0;
    setVoiceDuration(0);
    if (!isControlled) {
      voicePhaseRef.current = "recording";
      setUncontrolledPhase("recording");
    }
    const outcome = onVoicePress?.();
    if (outcome === false) {
      resetVoiceRecording(false);
      return false;
    }
    if (
      !isControlled &&
      outcome &&
      typeof (outcome as Promise<unknown>).then === "function"
    ) {
      const token = confirmTokenRef.current;
      (outcome as Promise<unknown>).then(
        (resolved) => {
          if (resolved === false && confirmTokenRef.current === token) {
            resetVoiceRecording(false);
          }
        },
        () => {
          if (confirmTokenRef.current !== token) return;
          resetVoiceRecording(true);
        }
      );
    }
    return true;
  }, [canStartVoiceRecording, isControlled, onVoicePress, resetVoiceRecording]);

  const handleVoicePointerDown = useCallback(
    (event: ReactPointerEvent<HTMLElement>) => {
      if (event.button !== 0 || !canStartVoiceRecording) return;
      suppressNextPressRef.current = true;
      const startedAt = uiClock.monotonic();
      const pointerId = event.pointerId;
      if (!startVoiceRecording()) {
        suppressNextPressRef.current = false;
        return;
      }
      const onRelease = (upEvent: PointerEvent) => {
        if (upEvent.pointerId !== pointerId) return;
        clearReleaseListeners();
        // Clear suppression after the pointerup/click turn so a pointer dragged
        // off the button never leaves the next keyboard/virtual press swallowed.
        queueMicrotask(() => {
          suppressNextPressRef.current = false;
        });
        if (
          voicePhaseRef.current === "recording" &&
          uiClock.monotonic() - startedAt >= VOICE_HOLD_THRESHOLD_MS
        ) {
          confirmVoiceRecording();
        }
      };
      const ownerWindow = event.currentTarget.ownerDocument.defaultView;
      ownerWindow?.addEventListener("pointerup", onRelease);
      ownerWindow?.addEventListener("pointercancel", onRelease);
      releaseCleanupRef.current = () => {
        ownerWindow?.removeEventListener("pointerup", onRelease);
        ownerWindow?.removeEventListener("pointercancel", onRelease);
      };
    },
    [
      canStartVoiceRecording,
      clearReleaseListeners,
      confirmVoiceRecording,
      startVoiceRecording,
    ]
  );

  const handleVoicePress = useCallback(() => {
    if (suppressNextPressRef.current) {
      suppressNextPressRef.current = false;
      return;
    }
    startVoiceRecording();
  }, [startVoiceRecording]);

  const startVoiceFromShortcut = useCallback(
    (ownerWindow: Window | null) => {
      const startedAt = uiClock.monotonic();
      if (!startVoiceRecording()) return false;
      if (!ownerWindow) return true;
      const onKeyUp = (upEvent: KeyboardEvent) => {
        if (upEvent.key.toLowerCase() !== "d" && upEvent.key !== "Control") return;
        clearReleaseListeners();
        if (
          voicePhaseRef.current === "recording" &&
          uiClock.monotonic() - startedAt >= VOICE_HOLD_THRESHOLD_MS
        ) {
          confirmVoiceRecording();
        }
      };
      ownerWindow.addEventListener("keyup", onKeyUp);
      releaseCleanupRef.current = () => {
        ownerWindow.removeEventListener("keyup", onKeyUp);
      };
      return true;
    },
    [clearReleaseListeners, confirmVoiceRecording, startVoiceRecording]
  );

  const cancelVoiceRecording = useCallback(() => {
    if (!resetVoiceRecording(true)) return;
    onVoiceCancel?.();
  }, [onVoiceCancel, resetVoiceRecording]);

  const cancelVoiceRecordingWithoutFocus = useCallback(() => {
    if (!resetVoiceRecording(false)) return;
    onVoiceCancel?.();
  }, [onVoiceCancel, resetVoiceRecording]);

  useEffect(() => clearReleaseListeners, [clearReleaseListeners]);

  useLayoutEffect(() => {
    if (isVoiceBusy || !shouldRestoreVoiceFocusRef.current) return;
    shouldRestoreVoiceFocusRef.current = false;

    const activeElement = document.activeElement;
    if (
      activeElement &&
      activeElement !== document.body &&
      activeElement !== document.documentElement
    ) {
      return;
    }

    const voiceTrigger = voiceTriggerRef.current;
    if (voiceTrigger && !voiceTrigger.disabled) {
      voiceTrigger.focus();
      return;
    }
    if (!disabled) promptRef.current?.focus();
  }, [disabled, isVoiceBusy, promptRef]);

  useEffect(() => {
    if (!isVoiceRecording || voicePending) return;

    const startedAt = uiClock.monotonic();
    const stopInterval = uiClock.every(100, () => {
      const nextDuration = (uiClock.monotonic() - startedAt) / 1000;
      voiceDurationRef.current = nextDuration;
      setVoiceDuration(nextDuration);
    });

    return () => stopInterval();
  }, [isVoiceRecording, voicePending]);

  useLayoutEffect(() => {
    if (isVoiceBusy && !voiceInputAvailable) {
      cancelVoiceRecordingWithoutFocus();
    }
  }, [cancelVoiceRecordingWithoutFocus, isVoiceBusy, voiceInputAvailable]);

  return {
    canStartVoiceRecording,
    cancelVoiceRecording,
    confirmVoiceRecording,
    handleVoicePointerDown,
    handleVoicePress,
    isVoiceBusy,
    isVoicePending,
    isVoiceRecording,
    isVoiceTranscribing,
    startVoiceFromShortcut,
    startVoiceRecording,
    voiceDuration,
    voicePhase,
    voiceTriggerRef,
  };
}
