import type {
  ChangeEvent,
  DOMAttributes,
  ReactNode,
  TextareaHTMLAttributes,
} from "react";
import type { AiInputMenuRegistration, AiInputRichValue } from "./richText";

/**
 * `selection`: something the person selected to ask about, such as an element of a page or an area of a screen. Its
 * tile shows its picture (`thumbnailSrc`) beside what they wrote about it (`name`).
 *
 * `video`: a video the composer can play (`mediaSrc`). Its tile shows the video's first frame; one the renderer cannot
 * decode shows as a file chip instead.
 */
export type AiInputAttachmentType =
  | "image"
  | "video"
  | "file"
  | "quote"
  | "snippet"
  | "selection";

/**
 * Where an attachment is in its upload. Image and video tiles show this on
 * the tile itself; a failed one is pressable to retry.
 */
export type AiInputAttachmentState = "ready" | "loading" | "error";
export type AiInputSize = "default" | "small";

export type AiInputVoicePhase = "idle" | "recording" | "transcribing";

export interface AiInputCaretRange {
  start: number;
  end: number;
}

export interface AiInputCaretHandle {
  readSelection: () => AiInputCaretRange | null;
  placeCaret: (plainOffset: number) => void;
}

export interface AiInputAttachment {
  id: string;
  type?: AiInputAttachmentType;
  name: string;
  meta?: string;
  thumbnailSrc?: string;
  /** A video's own bytes to play, such as a blob URL of the file staged. */
  mediaSrc?: string | undefined;
  alt?: string;
  /** Full plain text revealed on hover. Quote chips carry the whole selection; a file chip, the file's full path. */
  detail?: string;
  /** `meta` is a path: too wide for the chip, it loses its middle, not its end (`MiddleEllipsis`). */
  metaMiddleTruncate?: boolean | undefined;
  /** Shown under a file chip's `detail` on hover, such as the file's size. */
  detailMeta?: string | undefined;
  /** The snippet tile's mark, such as the brand of the app the text came from. */
  icon?: ReactNode;
  /** Called when a snippet is pressed to move its text into the prompt. */
  onExpand?: () => void;
  /** Defaults to "ready" — a settled attachment showing its own content. */
  state?: AiInputAttachmentState;
  onRemove?: () => void;
  /** Called when a failed attachment is pressed to upload again. */
  onRetry?: () => void;
}

export interface AiInputClipboard {
  readFiles?(): Promise<File[]>;
  readText(): Promise<string>;
  writeText(text: string): Promise<void>;
}

export type AiInputNativeAttributes = Omit<
  TextareaHTMLAttributes<HTMLTextAreaElement>,
  keyof DOMAttributes<HTMLTextAreaElement> | "defaultValue" | "value"
> &
  Omit<
    DOMAttributes<HTMLElement>,
    "children" | "dangerouslySetInnerHTML" | "onChange" | "onSubmit"
  >;

export type AiInputProps = AiInputNativeAttributes & {
  /** Runtime adapter for the custom Cut, Copy, and Paste menu actions. */
  clipboard?: AiInputClipboard;
  size?: AiInputSize;
  value?: string;
  defaultValue?: string;
  /** Native textarea change event. Use onValueChange for both plain and rich modes. */
  onChange?: (event: ChangeEvent<HTMLTextAreaElement>) => void;
  onValueChange?: (value: string) => void;
  onSubmit?: (value: string) => void;
  /**
   * Enables the shared rich editor even when there are no trigger menus.
   * Global/data/ARIA attributes and common DOM handlers are forwarded; native
   * textarea-only layout and form attributes do not apply in this mode.
   */
  richText?: boolean;
  /** Trigger menus such as `/skill` and `@plugin`. Supplying one enables rich text. */
  menuRegistrations?: readonly AiInputMenuRegistration[];
  /** Optional controlled structured value for restoring rich tokens. */
  richValue?: AiInputRichValue;
  /**
   * Projects a value set from outside (a restored draft, a hand-over from
   * another surface) into tokens, so serialized mentions come back as pills
   * instead of their wire text. Typing never re-projects.
   */
  richValueFromText?: ((text: string) => AiInputRichValue) | undefined;
  onRichValueChange?: (value: AiInputRichValue) => void;
  onRichSubmit?: (value: AiInputRichValue) => void;
  attachments?: AiInputAttachment[];
  onAttachmentRemove?: (attachment: AiInputAttachment) => void;
  onAttachPress?: () => void | Promise<void>;
  /** File drops on the shell. When set, enables the drop overlay and drag handlers. */
  onDropFiles?: (dataTransfer: DataTransfer) => void;
  /**
   * Files are being dragged over a surface around the input that takes the drop for it. When set, the shell shows
   * its drop overlay by this value and has no drag handlers of its own; leave `onDropFiles` out.
   */
  surfaceDropActive?: boolean | undefined;
  /**
   * Files on the clipboard at paste time. When set, a paste carrying files
   * routes here instead of inserting text, so Cmd/Ctrl+V attaches the same way
   * a drop does. Text-only pastes are untouched.
   */
  onPasteFiles?: (clipboardData: DataTransfer) => void;
  /**
   * A paste of plain text, from the keyboard or the edit menu. Return true to
   * take the text, such as to stage a long paste as a snippet attachment; the
   * prompt then leaves it out.
   */
  onPasteText?: (text: string) => boolean;
  /** Overlay title while files are dragged over; defaults to `ui_ai_drop_anything_here`. */
  dropPlaceholder?: string;
  onAccessPress?: () => void;
  /**
   * May return a promise; rejection aborts the recording UI. Returning `false`
   * means no recording starts here, and the recording UI never shows.
   */
  onVoicePress?: () => void | false | Promise<unknown>;
  onVoiceCancel?: () => void;
  /**
   * May return a promise; while it settles the toolbar shows a transcribing
   * state (cancellable via Escape or the cancel button) before returning idle.
   */
  onVoiceConfirm?: (durationSeconds: number) => void | Promise<unknown>;
  accessLabel?: string;
  attachLabel?: string;
  voiceLabel?: string;
  /** Optional imperative handle to read/restore plainText caret offsets safely across rich tokens. */
  caretHandleRef?: import("react").RefObject<AiInputCaretHandle | null> | undefined;
  /** Measured 0..1 capture level; omitted where no capture backs the button. */
  voiceLevel?: number | undefined;
  /** True while the microphone is still initializing: keeps the timer at 0:00 and waveform resting. */
  voicePending?: boolean | undefined;
  /** Optional controlled voice phase; when supplied, drives the recording UI directly. */
  voicePhase?: AiInputVoicePhase | undefined;
  /** Live recognized text streamed while dictating, shown cleanly above the waveform. */
  voiceTranscript?: string | undefined;
  sendLabel?: string;
  showAccessButton?: boolean;
  showAttachButton?: boolean;
  showVoiceButton?: boolean;
  toolbarLeading?: ReactNode;
  toolbarTrailing?: ReactNode;
  textareaClassName?: string;
  richEditorClassName?: string;
  textareaMaxHeight?: number;
  textareaMeasurementWidthMode?: "rendered" | "narrowest";
  textareaMinHeight?: number;
  onLayoutHeightChange?: (layout: {
    contentHeight: number;
    textareaHeight: number;
  }) => void;
  onTextareaHeightChange?: (height: number) => void;
  submitDisabled?: boolean;
  submitPending?: boolean;
};

/**
 * Props the composer hands on to one of its parts. They arrive destructured,
 * so a prop the host left out comes through as an explicit `undefined`.
 */
export type ForwardedAiInputProps<K extends keyof AiInputProps> = {
  [P in K]?: AiInputProps[P] | undefined;
};
