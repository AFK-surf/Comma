import type { CSSProperties, ReactNode, RefObject } from "react";
import { useCommaMessages } from "@comma/i18n/react";
import "../voice/ai-input-voice.css";
import { cx } from "../../utils";
import { AiInputAttachmentRow } from "../attachments/AiInputAttachmentRow";
import { AiInputImagePreview } from "../attachments/AiInputImagePreview";
import { AiInputVideoPreview } from "../attachments/AiInputVideoPreview";
import type { AttachmentPreview } from "../attachments/useAttachmentPreview";
import { AiInputDropOverlay } from "../files/AiInputDropOverlay";
import type { FileDrop } from "../files/useFileDrop";
import type { useAiInputAutoSize } from "../sizing/useAiInputAutoSize";
import {
  AI_INPUT_DROP_OVERLAY_MIN_HEIGHT_PX,
  AI_INPUT_SMALL_EXPANDED_TEXTAREA_MIN_HEIGHT_PX,
  AI_INPUT_SMALL_TEXTAREA_MIN_HEIGHT_PX,
  AI_INPUT_SMALL_TOOLBAR_HEIGHT_PX,
  aiInputAttachmentShell,
  aiInputComposer,
  aiInputContent,
  aiInputPromptTypography,
  aiInputShell,
  aiInputSmallAttachmentShell,
  aiInputSmallCompactContent,
  aiInputSmallCompactContentDefaultLeading,
  aiInputSmallCompactContentWithAccess,
  aiInputSmallCompactShell,
  aiInputSmallExpandedShell,
  aiInputSmallLayout,
  aiInputSmallShellMotion,
} from "../styles";
import type { AiInputAttachment, ForwardedAiInputProps } from "../types";
import type { VoiceRecordingPhase } from "../voice/useVoiceRecording";

export interface AiInputShellProps extends ForwardedAiInputProps<
  "className" | "dropPlaceholder" | "onAttachmentRemove"
> {
  attachments: AiInputAttachment[];
  attachmentsRef: RefObject<HTMLDivElement | null>;
  disabled: boolean;
  drop: FileDrop;
  hasLeadingControl: boolean;
  hasValue: boolean;
  isSmall: boolean;
  preview: AttachmentPreview;
  prompt: ReactNode;
  shellRef: RefObject<HTMLDivElement | null>;
  showAccessButton: boolean;
  sizing: ReturnType<typeof useAiInputAutoSize>;
  toolbar: ReactNode;
  voicePhase: VoiceRecordingPhase;
  voiceTranscript?: string | undefined;
}

/**
 * The composer's frame: the shell (the drop target, compact or expanded) with
 * the staged attachments on top, the resize surface the prompt and toolbar
 * share below them, and the overlays above it all.
 */
export const AiInputShell = ({
  attachments,
  attachmentsRef,
  className,
  disabled,
  drop: { dropActive, dropEnabled, shellDropProps },
  dropPlaceholder,
  hasLeadingControl,
  hasValue,
  isSmall,
  onAttachmentRemove,
  preview,
  prompt,
  shellRef,
  showAccessButton,
  sizing: { promptHeight, usesCompactLayout },
  toolbar,
  voicePhase,
  voiceTranscript,
}: AiInputShellProps) => {
  const messages = useCommaMessages();
  const hasAttachments = attachments.length > 0;
  const isVoiceBusy = voicePhase !== "idle";
  const trimmedTranscript = isVoiceBusy ? voiceTranscript?.trim() : undefined;
  const hasVoiceTranscript = Boolean(trimmedTranscript);
  // Empty composers hide the prompt while dictating so either the single-row
  // waveform capsule or the live transcript occupies the clean top slot.
  const collapsePromptForVoice = isVoiceBusy && !hasValue && !usesCompactLayout;
  const hidePromptForVoice = isVoiceBusy && !hasValue && usesCompactLayout;
  const dimPromptForVoice = isVoiceBusy && hasValue;
  const compactVoiceCapsule =
    !isSmall && isVoiceBusy && !hasValue && !hasAttachments && !hasVoiceTranscript;
  const shellStyle: CSSProperties | undefined = dropActive
    ? { minHeight: AI_INPUT_DROP_OVERLAY_MIN_HEIGHT_PX }
    : undefined;
  const smallComposerHeight = usesCompactLayout
    ? AI_INPUT_SMALL_TEXTAREA_MIN_HEIGHT_PX
    : `calc(${promptHeight + AI_INPUT_SMALL_TOOLBAR_HEIGHT_PX}px + var(--spacing-xs))`;

  const voicePreviewNode = hasVoiceTranscript ? (
    <div
      aria-live="polite"
      className={cx(
        "ai-input-voice-preview flex min-w-0 items-start gap-sm text-primary",
        aiInputPromptTypography,
        hasValue
          ? isSmall
            ? "mx-xs mt-xs border-t border-secondary pt-xs pb-xxs"
            : "mt-xxs border-t border-secondary pt-sm pb-xs"
          : isSmall
            ? "mx-xs"
            : "pb-xs"
      )}
      data-slot="ai-input-voice-preview"
      style={
        isSmall && !hasValue
          ? { minHeight: AI_INPUT_SMALL_EXPANDED_TEXTAREA_MIN_HEIGHT_PX }
          : undefined
      }
    >
      {hasValue ? (
        <span aria-hidden className="flex h-5 shrink-0 items-center">
          <span className="size-1.5 rounded-full bg-button-primary-bg" />
        </span>
      ) : null}
      <span className="min-w-0 flex-1 whitespace-pre-wrap break-words">
        {trimmedTranscript}
      </span>
    </div>
  ) : null;

  return (
    <div
      className={cx(
        aiInputShell,
        "relative",
        !isSmall &&
          (hasAttachments
            ? aiInputAttachmentShell
            : compactVoiceCapsule
              ? "px-lg py-md"
              : "px-lg pt-lg pb-md"),
        isSmall && aiInputSmallShellMotion,
        usesCompactLayout && !hasAttachments && aiInputSmallCompactShell,
        isSmall &&
          (hasAttachments
            ? aiInputSmallAttachmentShell
            : !usesCompactLayout && aiInputSmallExpandedShell),
        hasAttachments && "gap-md",
        disabled && "opacity-60",
        className
      )}
      data-drop-active={dropActive ? "true" : undefined}
      data-compact={isSmall ? String(usesCompactLayout) : undefined}
      data-voice-state={isVoiceBusy ? voicePhase : undefined}
      data-testid="ai-input-shell"
      ref={shellRef}
      style={shellStyle}
      {...shellDropProps}
    >
      <AiInputAttachmentRow
        attachments={attachments}
        onRemove={onAttachmentRemove}
        preview={preview}
        rowRef={attachmentsRef}
      />
      <div
        className={cx(
          isSmall && "t-resize",
          isSmall ? aiInputSmallLayout : aiInputComposer,
          // The drop overlay is inset and rounded: the prompt and its buttons
          // would show at its corners. Transparent rather than invisible, so the
          // prompt keeps its focus and caret through the drag.
          dropActive && "pointer-events-none opacity-0"
        )}
        style={
          isSmall
            ? hasVoiceTranscript
              ? {
                  paddingBottom: `calc(${AI_INPUT_SMALL_TOOLBAR_HEIGHT_PX}px + var(--spacing-xs))`,
                }
              : { height: smallComposerHeight }
            : undefined
        }
      >
        <div
          className={cx(
            aiInputContent,
            usesCompactLayout && aiInputSmallCompactContent,
            usesCompactLayout &&
              (showAccessButton
                ? aiInputSmallCompactContentWithAccess
                : hasLeadingControl
                  ? aiInputSmallCompactContentDefaultLeading
                  : "pl-1"),
            isSmall && !usesCompactLayout && "min-h-0 overflow-hidden px-xs",
            "transition-[opacity] duration-[var(--motion-duration-state-change)] ease-[var(--motion-easing-smooth-out)]",
            collapsePromptForVoice && "hidden",
            hidePromptForVoice && "pointer-events-none opacity-0",
            dimPromptForVoice && "pointer-events-none opacity-70"
          )}
          data-slot="ai-input-content"
          inert={isVoiceBusy || undefined}
          {...(hidePromptForVoice || collapsePromptForVoice
            ? { "aria-hidden": true }
            : {})}
        >
          {prompt}
        </div>
        {voicePreviewNode}
        {toolbar}
      </div>
      {dropEnabled ? (
        <AiInputDropOverlay
          active={dropActive}
          subtitle={messages.ui_ai_drop_types_hint()}
          title={dropPlaceholder ?? messages.ui_ai_drop_anything_here()}
        />
      ) : null}
      <AiInputImagePreview {...preview.dialogProps} />
      <AiInputVideoPreview {...preview.videoDialogProps} />
    </div>
  );
};
