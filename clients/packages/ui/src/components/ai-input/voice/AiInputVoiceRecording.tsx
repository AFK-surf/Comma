/* oxlint-disable jsx-a11y/no-noninteractive-element-interactions, jsx-a11y/prefer-tag-over-role -- Recording strip is a focusable control group that owns its Enter/Escape shortcuts, not a fieldset form grouping. */
import { useEffect, useRef, useState, type KeyboardEvent } from "react";
import { Button as AriaButton } from "react-aria-components";
import { CheckIcon, XIcon } from "../../icons";
import { Tooltip } from "../../tooltip";
import { cx } from "../../utils";
import { AiInputVoiceWaveform } from "./AiInputVoiceWaveform";
import {
  aiInputVoiceRecording,
  aiInputVoiceRecordingActions,
  aiInputVoiceRecordingConfirm,
  aiInputVoiceRecordingControl,
} from "../styles";
import {
  AI_INPUT_VOICE_DURATION_WIDTH_PX,
  formatVoiceDuration,
} from "./voiceRecording";

export const AiInputVoiceRecording = ({
  className,
  durationSeconds,
  level,
  pending = false,
  phase = "recording",
  recordingLabel,
  transcribingLabel,
  cancelLabel,
  confirmLabel,
  onCancel,
  onConfirm,
}: {
  className?: string;
  durationSeconds: number;
  /** Measured 0..1 capture level; omitted where no capture is wired up. */
  level?: number;
  /** True while the microphone is still initializing. */
  pending?: boolean;
  phase?: "recording" | "transcribing";
  recordingLabel: string;
  transcribingLabel?: string;
  cancelLabel: string;
  confirmLabel: string;
  onCancel: () => void;
  onConfirm: () => void;
}) => {
  const rootRef = useRef<HTMLDivElement>(null);
  const transcribing = phase === "transcribing";
  // Confirm mounts in the microphone button's exact slot: suppress its hover
  // tooltip until the pointer leaves or the button receives keyboard focus so
  // clicking the mic does not immediately flash a tooltip over the check mark.
  const [cancelTooltipArmed, setCancelTooltipArmed] = useState(false);
  const [confirmTooltipArmed, setConfirmTooltipArmed] = useState(false);

  const handleKeyDown = (event: KeyboardEvent<HTMLDivElement>) => {
    if (
      event.ctrlKey &&
      !event.metaKey &&
      !event.altKey &&
      !event.shiftKey &&
      event.key.toLowerCase() === "d"
    ) {
      event.preventDefault();
      event.stopPropagation();
      return;
    }

    if (event.key === "Escape") {
      event.preventDefault();
      event.stopPropagation();
      onCancel();
      return;
    }

    if (
      !transcribing &&
      event.key === "Enter" &&
      !event.shiftKey &&
      event.target === event.currentTarget
    ) {
      event.preventDefault();
      event.stopPropagation();
      onConfirm();
    }
  };

  useEffect(() => {
    rootRef.current?.focus();
  }, []);

  return (
    <div
      aria-keyshortcuts={transcribing ? "Escape" : "Enter Escape"}
      aria-label={transcribing ? (transcribingLabel ?? recordingLabel) : recordingLabel}
      className={cx(
        aiInputVoiceRecording,
        "outline-none focus-visible:shadow-focus-gray",
        className
      )}
      data-slot="ai-input-voice-recording"
      data-voice-pending={!transcribing && pending ? "true" : undefined}
      data-voice-phase={phase}
      onKeyDown={handleKeyDown}
      ref={rootRef}
      role="group"
      tabIndex={-1}
    >
      {transcribing ? (
        <span
          className="ai-input-voice-transcribing-label min-w-0 flex-1 truncate pl-xs text-sm leading-5 text-tertiary"
          data-slot="ai-input-voice-transcribing"
        >
          {transcribingLabel}
        </span>
      ) : (
        <>
          <AiInputVoiceWaveform
            label={recordingLabel}
            paused={pending}
            {...(level === undefined ? {} : { level })}
          />
          <span
            className="shrink-0 text-right text-sm font-medium tabular-nums leading-5 text-ai-input-panel-icon-primary"
            data-slot="ai-input-voice-duration"
            style={{ width: AI_INPUT_VOICE_DURATION_WIDTH_PX }}
          >
            {formatVoiceDuration(durationSeconds)}
          </span>
        </>
      )}
      <div
        className={aiInputVoiceRecordingActions}
        data-slot="ai-input-voice-recording-actions"
      >
        <Tooltip
          content={cancelLabel}
          isDisabled={!cancelTooltipArmed}
          placement="top"
          shortcut="Esc"
        >
          <AriaButton
            aria-label={cancelLabel}
            className={aiInputVoiceRecordingControl}
            onFocus={() => setCancelTooltipArmed(true)}
            onPointerLeave={() => setCancelTooltipArmed(true)}
            onPress={onCancel}
          >
            <XIcon className="size-4" />
          </AriaButton>
        </Tooltip>
        {transcribing ? (
          <span
            aria-hidden
            className={cx(aiInputVoiceRecordingConfirm, "pointer-events-none")}
            data-slot="ai-input-voice-transcribing-spinner"
          >
            <span
              className="size-3.5 animate-spin rounded-full border-2 border-current border-r-transparent"
              data-testid="ai-input-voice-spinner"
            />
          </span>
        ) : (
          <Tooltip
            content={confirmLabel}
            isDisabled={!confirmTooltipArmed}
            placement="top"
            shortcut="↩"
          >
            <AriaButton
              aria-label={confirmLabel}
              className={aiInputVoiceRecordingConfirm}
              onFocus={() => setConfirmTooltipArmed(true)}
              onPointerLeave={() => setConfirmTooltipArmed(true)}
              onPress={onConfirm}
            >
              <CheckIcon className="size-4" />
            </AriaButton>
          </Tooltip>
        )}
      </div>
    </div>
  );
};
