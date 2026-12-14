import {
  useCallback,
  useRef,
  type ChangeEvent,
  type CompositionEvent,
  type KeyboardEvent,
} from "react";
import { uiClock } from "../../../clock";
import { consumeWebKitImeConfirmation, isImeKeyEvent } from "../../utils";
import { getOrderedListNewlineEdit } from "../orderedList";
import type { ForwardedAiInputProps } from "../types";
import type { VoiceRecording } from "../voice/useVoiceRecording";

export interface PromptKeyboardOptions extends ForwardedAiInputProps<
  "maxLength" | "onCompositionEnd" | "onCompositionStart" | "onKeyDown"
> {
  disabled: boolean;
  /** Whether the ContextMenu key or Shift+F10 opens the plain prompt's edit menu. */
  editMenuEnabled: boolean;
  onChange: (event: ChangeEvent<HTMLTextAreaElement>) => void;
  onSubmit: () => void;
  openEditMenu: (pointer: null) => void;
  readOnly: boolean;
  voice: Pick<
    VoiceRecording,
    | "canStartVoiceRecording"
    | "isVoiceBusy"
    | "startVoiceFromShortcut"
    | "startVoiceRecording"
  >;
}

/**
 * The prompt's own keys: Ctrl+D starts dictation in either prompt; the plain
 * prompt also opens its edit menu from the keyboard and submits on Enter,
 * unless that Enter confirms an IME composition.
 */
export function usePromptKeyboard({
  disabled,
  editMenuEnabled,
  maxLength,
  onChange,
  onCompositionEnd,
  onCompositionStart,
  onKeyDown,
  onSubmit,
  openEditMenu,
  readOnly,
  voice: {
    canStartVoiceRecording,
    isVoiceBusy,
    startVoiceFromShortcut: triggerShortcut,
  },
}: PromptKeyboardOptions) {
  const composingRef = useRef(false);
  const lastCompositionEndAtRef = useRef<number | null>(null);

  const startVoiceFromShortcut = useCallback(
    (event: KeyboardEvent<HTMLElement>) => {
      if (
        !event.ctrlKey ||
        event.altKey ||
        event.metaKey ||
        event.shiftKey ||
        event.key.toLowerCase() !== "d" ||
        composingRef.current ||
        isImeKeyEvent(event.nativeEvent)
      ) {
        return false;
      }
      if (isVoiceBusy) {
        event.preventDefault();
        return true;
      }
      if (!canStartVoiceRecording || event.repeat) {
        return false;
      }

      event.preventDefault();
      triggerShortcut(event.currentTarget.ownerDocument.defaultView);
      return true;
    },
    [canStartVoiceRecording, isVoiceBusy, triggerShortcut]
  );

  const handleKeyDown = (event: KeyboardEvent<HTMLTextAreaElement>) => {
    onKeyDown?.(event);
    if (event.defaultPrevented) return;
    if (startVoiceFromShortcut(event)) return;

    if (
      editMenuEnabled &&
      (event.key === "ContextMenu" || (event.shiftKey && event.key === "F10"))
    ) {
      event.preventDefault();
      openEditMenu(null);
      return;
    }

    if (event.key !== "Enter") return;
    if (
      isImeKeyEvent(event.nativeEvent) ||
      consumeWebKitImeConfirmation(lastCompositionEndAtRef)
    ) {
      event.preventDefault();
    } else if (event.shiftKey && !composingRef.current) {
      if (disabled || readOnly) return;
      const textarea = event.currentTarget;
      const start = textarea.selectionStart ?? textarea.value.length;
      const end = textarea.selectionEnd ?? textarea.value.length;
      const edit = getOrderedListNewlineEdit(textarea.value, start, end);
      if (!edit) return;

      const replaceStart =
        edit.kind === "continue" ? Math.min(start, end) : edit.deleteStart;
      const replaceEnd =
        edit.kind === "continue" ? Math.max(start, end) : edit.deleteEnd;
      const insertText = edit.kind === "continue" ? edit.insertText : "";
      const nextLength =
        textarea.value.length - (replaceEnd - replaceStart) + insertText.length;
      if (maxLength !== undefined && nextLength > maxLength) return;

      event.preventDefault();
      const nextCaret = replaceStart + insertText.length;
      textarea.setRangeText(insertText, replaceStart, replaceEnd, "end");
      textarea.setSelectionRange(nextCaret, nextCaret);
      onChange({
        target: textarea,
        currentTarget: textarea,
      } as ChangeEvent<HTMLTextAreaElement>);
    } else if (!event.shiftKey && !composingRef.current) {
      event.preventDefault();
      onSubmit();
    }
  };

  const handleRichKeyDown = (event: KeyboardEvent<HTMLDivElement>) => {
    onKeyDown?.(event);
    if (event.defaultPrevented) return;
    startVoiceFromShortcut(event);
  };

  const handleCompositionStart = (event: CompositionEvent<HTMLTextAreaElement>) => {
    composingRef.current = true;
    onCompositionStart?.(event);
  };

  const handleCompositionEnd = (event: CompositionEvent<HTMLTextAreaElement>) => {
    composingRef.current = false;
    lastCompositionEndAtRef.current = uiClock.now();
    onCompositionEnd?.(event);
  };

  return {
    handleCompositionEnd,
    handleCompositionStart,
    handleKeyDown,
    handleRichKeyDown,
  };
}
