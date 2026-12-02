import { useCallback, useEffect, useRef, useState } from "react";
import { useCommaMessages } from "@comma/i18n/react";
import { Button as AriaButton, type PressEvent } from "react-aria-components";
import { ArrowUpIcon, MicrophoneFilledIcon } from "../../icons";
import { cx } from "../../utils";
import {
  aiInputControlSmallSize,
  aiInputIconButton,
  aiInputSendButton,
} from "../styles";
import type { PromptValue } from "../prompt/usePromptValue";
import type { ForwardedAiInputProps } from "../types";
import type { VoiceRecording } from "../voice/useVoiceRecording";
import { PrimaryActionTooltip, VoiceInputTooltip } from "./toolbarTooltips";

export interface ToolbarSendControlsProps extends ForwardedAiInputProps<
  "sendLabel" | "toolbarTrailing" | "voiceLabel"
> {
  dropActive: boolean;
  isSmall: boolean;
  showVoiceButton: boolean;
  /** Whether there is something to send, whether it can go now, and sending it. */
  submit: Pick<PromptValue, "canSubmit" | "filled" | "handleSubmit">;
  submitPending: boolean;
  voice: VoiceRecording;
}

/**
 * The trailing controls: the host's slot, the voice button once there is
 * something to send, and the send button, which starts dictation instead
 * while the prompt is empty.
 */
export const ToolbarSendControls = ({
  dropActive,
  isSmall,
  sendLabel,
  showVoiceButton,
  submit: { canSubmit, filled, handleSubmit },
  submitPending,
  toolbarTrailing,
  voice,
  voiceLabel,
}: ToolbarSendControlsProps) => {
  const messages = useCommaMessages();
  const {
    canStartVoiceRecording,
    handleVoicePointerDown,
    handleVoicePress,
    voiceTriggerRef,
  } = voice;
  const resolvedVoiceLabel = voiceLabel ?? messages.ui_ai_voice_input();
  const resolvedSendLabel = sendLabel ?? messages.ui_ai_send_message();
  const showSendAsVoice = showVoiceButton && !filled && !submitPending;
  const voiceInputTooltipPrefix = messages.ui_ai_click_or_hold();
  const voiceInputTooltipSuffix = messages.ui_ai_to_dictate();
  const [primaryTooltipSuppressed, setPrimaryTooltipSuppressed] = useState(false);
  const primaryReleaseModeRef = useRef<"hover" | "focus">("hover");
  const primaryButtonRef = useRef<HTMLButtonElement | null>(null);

  const setPrimaryButtonRef = useCallback(
    (node: HTMLButtonElement | null) => {
      primaryButtonRef.current = node;
      if (showSendAsVoice) {
        voiceTriggerRef.current = node;
      }
    },
    [showSendAsVoice, voiceTriggerRef]
  );

  // Clicking Send clears the prompt and turns the primary slot into Voice under
  // the stationary pointer; keep its tooltip quiet until the pointer or focus
  // moves on so the dictation bubble never pops up over the dock above it.
  useEffect(() => {
    if (!primaryTooltipSuppressed || primaryReleaseModeRef.current !== "hover") return;
    const button = primaryButtonRef.current;
    const release = () => setPrimaryTooltipSuppressed(false);
    const handleDocumentPointerMove = (event: PointerEvent) => {
      if (
        !button ||
        !(event.target instanceof Node) ||
        !button.contains(event.target)
      ) {
        release();
      }
    };
    button?.addEventListener("pointerleave", release);
    button?.addEventListener("mouseleave", release);
    document.addEventListener("pointermove", handleDocumentPointerMove, {
      passive: true,
    });
    return () => {
      button?.removeEventListener("pointerleave", release);
      button?.removeEventListener("mouseleave", release);
      document.removeEventListener("pointermove", handleDocumentPointerMove);
    };
  }, [primaryTooltipSuppressed]);

  const handlePrimaryBlur = useCallback(() => {
    if (primaryReleaseModeRef.current === "focus") {
      setPrimaryTooltipSuppressed(false);
    }
  }, []);

  const handlePrimaryPress = useCallback(
    (event: PressEvent) => {
      if (showSendAsVoice) {
        handleVoicePress();
        return;
      }
      primaryReleaseModeRef.current =
        event.pointerType === "keyboard" ? "focus" : "hover";
      setPrimaryTooltipSuppressed(true);
      handleSubmit();
    },
    [handleSubmit, handleVoicePress, showSendAsVoice]
  );

  const sendButton = (
    <AriaButton
      aria-label={
        submitPending
          ? messages.ui_ai_sending_message()
          : showSendAsVoice
            ? resolvedVoiceLabel
            : resolvedSendLabel
      }
      className={cx(
        aiInputSendButton,
        aiInputControlSmallSize,
        isSmall && "pointer-events-auto",
        showSendAsVoice || (canSubmit && !dropActive) || submitPending
          ? "bg-button-primary-bg text-ai-input-panel-icon-fg hover:bg-button-primary-bg-hover"
          : "bg-ai-input-panel-bg-disabled text-ai-input-panel-icon-disabled"
      )}
      data-submit-state={submitPending ? "pending" : "idle"}
      isDisabled={
        dropActive || (showSendAsVoice ? !canStartVoiceRecording : !canSubmit)
      }
      isPending={submitPending}
      onBlur={handlePrimaryBlur}
      onPointerDown={showSendAsVoice ? handleVoicePointerDown : undefined}
      onPress={handlePrimaryPress}
      ref={setPrimaryButtonRef}
    >
      {submitPending ? (
        <span
          aria-hidden
          className="size-3.5 animate-spin rounded-full border-2 border-current border-r-transparent"
          data-testid="ai-input-submit-spinner"
        />
      ) : showSendAsVoice ? (
        <MicrophoneFilledIcon className="size-4" />
      ) : (
        <ArrowUpIcon className="size-4" />
      )}
    </AriaButton>
  );

  return (
    <>
      {toolbarTrailing}
      {showVoiceButton && filled ? (
        <VoiceInputTooltip
          prefix={voiceInputTooltipPrefix}
          suffix={voiceInputTooltipSuffix}
        >
          <AriaButton
            aria-label={resolvedVoiceLabel}
            className={cx(
              aiInputIconButton,
              aiInputControlSmallSize,
              isSmall && "pointer-events-auto",
              "bg-transparent hover:bg-quaternary"
            )}
            isDisabled={dropActive || !canStartVoiceRecording}
            onPointerDown={handleVoicePointerDown}
            onPress={handleVoicePress}
            ref={voiceTriggerRef}
          >
            <MicrophoneFilledIcon className="size-4" />
          </AriaButton>
        </VoiceInputTooltip>
      ) : null}
      <PrimaryActionTooltip
        isDisabled={primaryTooltipSuppressed}
        mode={showSendAsVoice ? "voice" : "send"}
        newLineLabel={messages.ui_ai_new_line()}
        sendLabel={messages.ui_ai_send()}
        voicePrefix={voiceInputTooltipPrefix}
        voiceSuffix={voiceInputTooltipSuffix}
      >
        {sendButton}
      </PrimaryActionTooltip>
    </>
  );
};
