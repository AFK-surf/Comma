import { coreErrorMessage } from "@comma/core/request-failure";
import { commaProductMarkPathData } from "@comma/config";
import { isReducedMotionEnabled } from "@comma/ui/tokens";
import {
  AGENT_CARD_FOLD_MS,
  type AgentSurfaceSnapshot,
  animateAgentSurfaceExit,
  animateAgentSurfaceReopen,
  readAgentSurfaceSnapshot,
} from "../agent-card/AgentCard";
import { ComposerVeil } from "./ComposerVeil";
import { modelMentionMenu } from "./modelMentionMenu";
import { peopleMentionMenu } from "./peopleMentionMenu";
import { slackMentionMenu as buildSlackMentionMenu } from "./slackMentionMenu";
import { uiClock } from "@comma/ui/clock";
import {
  AiInput,
  AI_INPUT_SMALL_TEXTAREA_MIN_HEIGHT_PX,
  type AiInputAttachment,
  type AiInputCaretHandle,
  type AiInputMenuGroup,
  type AiInputMenuItem,
  type AiInputMenuRegistration,
  type AiInputSize,
} from "@comma/ui/components/ai-input";
import {
  CubeIcon,
  FileTextIcon,
  GlobeIcon,
  PaperclipIcon,
} from "@comma/ui/components/icons";
import { isImeKeyEvent } from "@comma/ui/components/utils";
import { resolveProviderBrandLogo } from "@comma/ui/components/provider-brand-logos";
import { taskNeutralIcon, taskStatusIcon } from "@comma/ui/components/task-workspace";
import { toast } from "@comma/ui/components/toast";
import { formatRelativeDate } from "@comma/i18n";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import {
  memo,
  useCallback,
  useEffect,
  useId,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  type KeyboardEvent,
  type ReactNode,
} from "react";
import { nativePlatformClipboard } from "../../../nativePlatformActions";
import type { CommaSkill } from "@comma/core/api-schemas";
import type { RecommendationSource } from "@comma/recommendation-contract";
import { animateSuggestionAcceptance } from "../suggestions/suggestionAcceptanceMotion";
import { chatQuoteLabel, type ChatDraftQuote } from "./draftQuotes";
import {
  chatSnippetTitle,
  PASTED_SNIPPET_MIN_LENGTH,
  type ChatDraftSnippet,
} from "./draftSnippets";
import {
  useComposerDraft,
  type ComposerDraftFill,
  type ComposerDraftSource,
} from "./conversationDraft";
import { deriveMentionedSkills } from "./mentions";
import { toolCommand, toolCommands } from "./toolCommands";
import { RequestPersonAvatar } from "../../tasks/RequestPersonAvatar";
import { linkMentionPlainText, taskMentionPlainText } from "@comma/core/chat";
import {
  MENTION_MENU_ID,
  projectMentionTokens,
  type ProjectedSkill,
} from "./mentionProjection";
import { createPortal } from "react-dom";
import { renderToStaticMarkup } from "react-dom/server";
import {
  attachmentMeta,
  localDirectory,
  formatAttachmentSize,
  useFileIntake,
  useUploadFailureToast,
} from "./fileIntake";
import { draftUploadPreviewRef, isGroupImagePreviewPath } from "@comma/core/chat";
import {
  draftVideoTile,
  draftVideoType,
  useDraftVideoStreams,
  type DraftFiles,
} from "./draftVideos";
import type {
  AttachmentUploadInput,
  ChatImagePreviewRef,
  DraftAttachment,
  LocalFilePreview,
} from "@comma/core/chat";
import {
  insertDictationText,
  useComposerDictation,
  type CaretRange,
} from "./useComposerDictation";
import {
  driveMentionSections,
  SLACK_PLUGIN_ID,
  type ComposerDriveMentionItem,
  type ComposerMentionSources,
  type ComposerRoutineMentionItem,
} from "./useComposerMentionSources";
import { DriveFileIcon } from "../../drive/DriveFileIcon";
import { MAC_APPS_PLUGIN_ID, MacAppsPluginIcon } from "../../plugins/MacApps";
import {
  isLocalFilePreviewRef,
  useLocalFilePreviews,
} from "../thread/attachments/useLocalFilePreviews";

// The compact composer uses the small layout; collapsed height comes from it.
const COMPACT_TEXTAREA_MIN_HEIGHT = AI_INPUT_SMALL_TEXTAREA_MIN_HEIGHT_PX;

/** Tasks the "@" panel's Tasks section lists before its "View more" row. */
const TASK_MENU_LIMIT = 5;

/** Files the "@" panel's Drive section lists before its "View more" row. */
const DRIVE_MENU_LIMIT = 5;

const EMPTY_SNIPPETS: readonly ChatDraftSnippet[] = [];
const EMPTY_STAGED_ATTACHMENTS: readonly AiInputAttachment[] = [];

/** English affordance synonyms; the localized label itself also matches. */
const addFilesKeywords = [
  "file",
  "files",
  "folder",
  "folders",
  "upload",
  "attach",
  "attachment",
] as const;

const toolCommandSkillIds = new Set(toolCommands.map((command) => command.skillId));

/**
 * A Routine source's brand mark (Linear, Notion, ...): its bundled logo, else
 * its icon URL. Unbranded sources show `fallback`.
 */
function RoutineSourceIcon({
  fallback,
  source,
}: {
  fallback: ReactNode;
  source: RecommendationSource | undefined;
}) {
  const [failedIconUrl, setFailedIconUrl] = useState<string>();
  const BrandLogo = resolveProviderBrandLogo(source?.appId);
  if (BrandLogo) {
    return <BrandLogo />;
  }
  const iconUrl = source?.iconUrl;
  if (iconUrl && failedIconUrl !== iconUrl) {
    return (
      <img
        alt=""
        draggable={false}
        onError={() => setFailedIconUrl(iconUrl)}
        src={iconUrl}
      />
    );
  }
  return <>{fallback}</>;
}

/** Unbranded routine mentions show what the mention is: a link or a Task. */
function RoutineMentionIcon({ routine }: { routine: ComposerRoutineMentionItem }) {
  return (
    <RoutineSourceIcon
      fallback={routine.kind === "task" ? taskNeutralIcon() : <GlobeIcon />}
      source={routine.source}
    />
  );
}

function PluginMentionIcon({
  brand,
  id,
  name,
}: {
  brand: string | null | undefined;
  id: string;
  name: string;
}) {
  if (id === MAC_APPS_PLUGIN_ID) {
    return <MacAppsPluginIcon />;
  }
  const BrandLogo = resolveProviderBrandLogo(brand ?? name);
  if (BrandLogo) {
    return <BrandLogo />;
  }
  return (
    <span
      aria-hidden
      className="flex size-5 items-center justify-center rounded-xs bg-quaternary text-xs font-medium uppercase text-secondary"
    >
      {name.slice(0, 1)}
    </span>
  );
}

/**
 * The ref a draft image renders its own thumbnail from, if it has one. An
 * attachment without one will never receive a preview, so it must not be held
 * in a loading state waiting for something that is not coming. One still
 * uploading shows from the bytes the core holds; the preview is kept by the
 * attachment's id, so it stays as the ref moves to the uploaded file. A
 * message's attachment stored by reference has no bytes here: it shows from
 * the stored file.
 */
const imagePreviewRef = (attachment: DraftAttachment) =>
  isLocalFilePreviewRef(attachment.id)
    ? attachment.id
    : attachment.status === "uploading"
      ? attachment.byReference
        ? undefined
        : draftUploadPreviewRef(attachment.id)
      : attachment.path && isGroupImagePreviewPath(attachment.path)
        ? attachment.path
        : undefined;

/** A row over the tools of the "/" menu that does something here, not a skill for the message. */
export interface ComposerCommand {
  id: string;
  icon: ReactNode;
  label: string;
  description: string;
  run: () => void;
}

/** What the composer writes when it is not a message: said over the input, left by Esc or by deleting from nothing. */
export interface ComposerMode {
  id: string;
  /** What it writes about: another one takes the keyboard anew. */
  about?: string | undefined;
  head: ReactNode;
  placeholder: string;
  /** The placeholder is on its way out for another. */
  turning?: boolean | undefined;
  /** What Tab or → writes into an empty input. */
  offer?: string | undefined;
  onLeave: () => void;
}

// Memoized so stream-chunk emits (which change channel state but not the
// draft or any composer input) skip the composer subtree entirely.
export const Composer = memo(function Composer({
  command: ownCommand,
  dictationScopeKey,
  disabled = false,
  draftSource,
  draftAttachments = [],
  draftFiles,
  draftQuotes = [],
  draftSnippets = EMPTY_SNIPPETS,
  fill,
  mentionSources,
  mode,
  modeHost,
  workerMention = false,
  onAcceptSuggestion,
  onAttachFiles,
  onDraftChange,
  onPickAttachments,
  onPreviewLocalFile,
  onRemoveAttachment,
  onExpandSnippet,
  onPasteSnippet,
  onRemoveQuote,
  onRemoveSnippet,
  onRetryAttachment,
  onSend,
  placeholder,
  sendLabel,
  suggestion,
  showVoiceButton = false,
  keepAttachSlot = false,
  size,
  skills = [],
  stagedAttachments = EMPTY_STAGED_ATTACHMENTS,
  controlCommandsEnabled = false,
  submitDisabled,
  submitPending = false,
  surfaceDropActive,
  toolbarLeading,
  variant = "default",
}: {
  command?: ComposerCommand | undefined;
  mode?: ComposerMode | undefined;
  /** Optional host element (e.g. above composer docks in `.comma-chat-composer-frame`) for `mode.head`. */
  modeHost?: Element | null | undefined;
  /** Changing this key (e.g. switching conversations) cancels any in-flight dictation. */
  dictationScopeKey?: string | undefined;
  disabled?: boolean | undefined;
  /** The draft this composer edits. It subscribes alone, so a keystroke
   *  re-renders the composer and not the conversation around it. */
  draftSource: ComposerDraftSource;
  draftAttachments?: DraftAttachment[];
  /**
   * The Group and conversation the draft's files upload to: a staged video plays from its upload there. Without it a
   * staged video shows as a file.
   */
  draftFiles?: DraftFiles | undefined;
  draftQuotes?: ChatDraftQuote[];
  draftSnippets?: readonly ChatDraftSnippet[] | undefined;
  fill?: ComposerDraftFill | undefined;
  /** Tasks, routines, and plugins for the "@" panel; Add works without it. */
  mentionSources?: ComposerMentionSources | undefined;
  /**
   * A shared task: "@" offers its Worker (Comma) alone, named as `@Comma`, which wakes it; none of the account's own
   * Tasks, Routines, Plugins or Drive, which are no one else's there.
   */
  workerMention?: boolean | undefined;
  onAcceptSuggestion?: (() => void) | undefined;
  suggestion?: string | undefined;
  onAttachFiles?: (files: AttachmentUploadInput[]) => void;
  onDraftChange: (draft: string) => void;
  onPickAttachments?: () => unknown;
  onPreviewLocalFile?:
    | ((
        previewRef: ChatImagePreviewRef,
        signal?: AbortSignal
      ) => Promise<LocalFilePreview | undefined>)
    | undefined;
  onRemoveAttachment?: (id: string) => void;
  onExpandSnippet?: ((snippet: ChatDraftSnippet) => void) | undefined;
  /** Takes a paste of at least `PASTED_SNIPPET_MIN_LENGTH` characters. */
  onPasteSnippet?: ((text: string) => void) | undefined;
  onRemoveQuote?: (id: string) => void;
  onRemoveSnippet?: ((id: string) => void) | undefined;
  onRetryAttachment?: (id: string) => void;
  onSend: (
    draft: string,
    options: {
      clientRequestId?: string;
      targetWidgetId?: string | undefined;
      attachedTexts?:
        | readonly { readonly source?: string; readonly text: string }[]
        | undefined;
      skills: { location: string }[];
    }
  ) => unknown;
  placeholder?: string;
  sendLabel?: string;
  showVoiceButton?: boolean;
  /**
   * Keeps the add button in place, disabled, while the surface takes no files yet (Home before its chat is bound),
   * so the input does not open with an empty gap where it will be.
   */
  keepAttachSlot?: boolean;
  size?: AiInputSize;
  skills?: CommaSkill[];
  /**
   * Attachments the surface around the composer holds itself, such as an element picked on a page or an area marked
   * on a screen: they show after the draft's files, as the draft's files do. The surface sends them with the message.
   */
  stagedAttachments?: readonly AiInputAttachment[] | undefined;
  /** Only the group Router chat currently accepts Salix control commands. */
  controlCommandsEnabled?: boolean;
  submitDisabled: boolean;
  submitPending?: boolean;
  /** Set when the surface around the composer takes dropped files for it: files are dragged over that surface. */
  surfaceDropActive?: boolean | undefined;
  toolbarLeading?: ReactNode;
  variant?: "default" | "compact";
}) {
  const locale = useCommaLocale();
  const messages = useCommaMessages();
  const draft = useComposerDraft(draftSource);
  const driveRetryLabel = messages.common_retry();
  const shellRef = useRef<HTMLDivElement | null>(null);
  const caretHandleRef = useRef<AiInputCaretHandle | null>(null);
  const [dictationFill, setDictationFill] = useState<
    { draft: string; caretOffset: number } | undefined
  >(undefined);
  const handleDictationInsert = useCallback(
    (text: string, caret?: CaretRange) => {
      const current = draftSource.getSnapshot();
      const { nextDraft, caretOffset } = insertDictationText(current, text, caret);
      if (nextDraft === current) return;
      onDraftChange(nextDraft);
      setDictationFill({ draft: nextDraft, caretOffset });
    },
    [draftSource, onDraftChange]
  );
  const dictation = useComposerDictation({
    caretHandleRef,
    enabled: showVoiceButton && !disabled,
    onInsert: handleDictationInsert,
  });
  const cancelDictation = dictation.cancel;
  // Switching conversations drops an in-flight dictation so words never land
  // in another thread's draft.
  const prevDictationScopeRef = useRef(dictationScopeKey);
  useEffect(() => {
    if (prevDictationScopeRef.current !== dictationScopeKey) {
      prevDictationScopeRef.current = dictationScopeKey;
      cancelDictation();
    }
  }, [cancelDictation, dictationScopeKey]);
  const uploadErrorToastId = `chat-upload-error-${useId()}`;
  const driveAttachErrorToastId = `chat-drive-attach-error-${useId()}`;
  const [compactTextareaHeight, setCompactTextareaHeight] = useState(
    COMPACT_TEXTAREA_MIN_HEIGHT
  );
  // Key the exclusion set by VALUE: the mentioned-skill set changes on very
  // few keystrokes (only when a /mention is completed or removed), and the
  // menu registrations below must keep their identity for every keystroke in
  // between so AiInput's registration-driven work is not re-created per key.
  const excludedLocationsKey = useMemo(
    () =>
      deriveMentionedSkills(draft, skills)
        .map((skill) => skill.location)
        .toSorted()
        .join("\n"),
    [draft, skills]
  );
  // A `/<skill>` that arrived as text (a restored draft, a skill's "Try in
  // Chat") shows as the pill the "/" menu inserts, with the menu's glyph.
  const projectableSkills = useMemo<ProjectedSkill[]>(
    () =>
      skills.flatMap((skill) => {
        const command = toolCommand(skill.skill_id);
        if (!command && skill.activation === "per-message") return [];
        return [
          {
            skillId: skill.skill_id,
            label: command?.label(messages, locale) ?? skill.name,
            description: command
              ? command.describe(messages)
              : skill.description || skill.location,
            location: skill.location,
            iconMarkup: renderToStaticMarkup(
              command ? command.icon : <CubeIcon className="size-4!" />
            ),
            ...(command ? { variant: "command" as const } : {}),
          },
        ];
      }),
    [locale, messages, skills]
  );
  const richValueFromText = useCallback(
    (text: string) => projectMentionTokens(text, projectableSkills),
    [projectableSkills]
  );
  const excludedLocations = useMemo(
    () => new Set(excludedLocationsKey === "" ? [] : excludedLocationsKey.split("\n")),
    [excludedLocationsKey]
  );
  // A file still uploading goes with the message, which waits for it.
  const hasAttachment = draftAttachments.some(
    (attachment) =>
      attachment.status === "uploaded" || attachment.status === "uploading"
  );
  const anyFailed = draftAttachments.some(
    (attachment) => attachment.status === "failed"
  );
  // A staged quote or snippet is message content in its own right, so it
  // alone can satisfy the "something to send" gate the same way an upload does.
  // (so can what the surface around the composer staged: a selection with its note)
  const hasStaged =
    draftQuotes.length > 0 || draftSnippets.length > 0 || stagedAttachments.length > 0;
  const effectiveSubmitDisabled =
    submitDisabled || anyFailed || (!draft.trim() && !hasAttachment && !hasStaged);
  const localImagePreviewRequests = useMemo(
    () =>
      draftAttachments.flatMap((attachment) => {
        const previewRef = imagePreviewRef(attachment);
        return attachment.isImage && attachment.status !== "failed" && previewRef
          ? [{ key: attachment.id, previewRef }]
          : [];
      }),
    [draftAttachments]
  );
  const localImagePreviews = useLocalFilePreviews(
    localImagePreviewRequests,
    onPreviewLocalFile
  );
  const { holders: draftVideoHolders, streamOf: draftVideoStream } =
    useDraftVideoStreams(draftAttachments, draftFiles);
  const quoteAttachments = useMemo<AiInputAttachment[]>(
    () =>
      draftQuotes.map((quote) => ({
        detail: quote.text,
        id: quote.id,
        name: chatQuoteLabel(quote.text),
        onRemove: () => onRemoveQuote?.(quote.id),
        type: "quote" as const,
      })),
    [draftQuotes, onRemoveQuote]
  );
  const handlePasteText = useCallback(
    (text: string) => {
      if (disabled || !onPasteSnippet || text.length < PASTED_SNIPPET_MIN_LENGTH) {
        return false;
      }
      onPasteSnippet(text);
      return true;
    },
    [disabled, onPasteSnippet]
  );
  const snippetAttachments = useMemo<AiInputAttachment[]>(
    () =>
      draftSnippets.map((snippet) => ({
        icon: <RoutineSourceIcon fallback={<FileTextIcon />} source={snippet.source} />,
        id: snippet.id,
        name: chatSnippetTitle(snippet.text),
        ...(onExpandSnippet ? { onExpand: () => onExpandSnippet(snippet) } : {}),
        onRemove: () => onRemoveSnippet?.(snippet.id),
        type: "snippet" as const,
      })),
    [draftSnippets, onExpandSnippet, onRemoveSnippet]
  );
  const fileAttachments = useMemo<AiInputAttachment[]>(
    () =>
      draftAttachments.map((attachment) => {
        const meta = attachmentMeta(
          attachment,
          locale,
          messages.chat_uploading(),
          messages.chat_upload_failed()
        );
        // A file named by its path on this computer: the folder it is in; on hover, its full path and size.
        const local =
          attachment.localPath &&
          attachment.status !== "uploading" &&
          attachment.status !== "failed"
            ? attachment.localPath
            : undefined;
        const video =
          draftFiles && draftVideoType(attachment)
            ? draftVideoTile(attachment, draftVideoStream(attachment.id))
            : undefined;
        if (video)
          return {
            id: attachment.id,
            name: attachment.name,
            onRemove: () => onRemoveAttachment?.(attachment.id),
            onRetry: () => onRetryAttachment?.(attachment.id),
            state: video.state,
            type: "video" as const,
            ...(meta ? { meta } : {}),
            ...(video.mediaSrc ? { mediaSrc: video.mediaSrc } : {}),
          };
        const preview = localImagePreviews.get(attachment.id);
        // Keep the loading tile until the thumbnail is ready or unavailable.
        // Upload completion can precede the separate thumbnail request.
        const awaitingThumbnail =
          attachment.isImage &&
          attachment.status === "uploaded" &&
          onPreviewLocalFile !== undefined &&
          imagePreviewRef(attachment) !== undefined &&
          preview?.status !== "ready" &&
          preview?.status !== "unavailable";
        const inputAttachment: AiInputAttachment = {
          id: attachment.id,
          name: attachment.name,
          onRemove: () => onRemoveAttachment?.(attachment.id),
          // Image tiles carry their upload state on the tile itself; the file
          // chip keeps showing it as meta text.
          onRetry: () => onRetryAttachment?.(attachment.id),
          state:
            attachment.status === "failed"
              ? "error"
              : attachment.status === "uploading" || awaitingThumbnail
                ? "loading"
                : "ready",
          type: attachment.isImage ? "image" : "file",
        };
        if (local) {
          inputAttachment.meta = localDirectory(local);
          inputAttachment.metaMiddleTruncate = true;
          inputAttachment.detail = local;
          inputAttachment.detailMeta = formatAttachmentSize(attachment.size, locale);
        } else if (meta) {
          inputAttachment.meta = meta;
        }
        if (preview?.status === "ready") {
          inputAttachment.thumbnailSrc = preview.url;
        }
        return inputAttachment;
      }),
    [
      draftAttachments,
      draftFiles,
      draftVideoStream,
      localImagePreviews,
      locale,
      messages,
      onPreviewLocalFile,
      onRemoveAttachment,
      onRetryAttachment,
    ]
  );
  // Quotes lead the row: they are the reason the message exists, and they are
  // also what the sent message puts first. Snippets are text, so they come
  // before the files.
  const aiAttachments = useMemo(
    () => [
      ...quoteAttachments,
      ...snippetAttachments,
      ...fileAttachments,
      ...stagedAttachments,
    ],
    [fileAttachments, quoteAttachments, snippetAttachments, stagedAttachments]
  );
  useUploadFailureToast(
    draftAttachments,
    uploadErrorToastId,
    onRetryAttachment,
    onRemoveAttachment
  );

  const compactExpanded =
    variant === "compact" &&
    (compactTextareaHeight > COMPACT_TEXTAREA_MIN_HEIGHT || aiAttachments.length > 0);
  const reportCompactLayout = useCallback(
    (layout: { textareaHeight: number }) =>
      setCompactTextareaHeight(layout.textareaHeight),
    []
  );
  const submit = (value: string) => {
    if ((!value.trim() && !hasAttachment && !hasStaged) || effectiveSubmitDisabled) {
      return;
    }
    onSend(value, {
      skills: deriveMentionedSkills(value, skills),
    });
  };

  const playedFillRef = useRef<ComposerDraftFill | undefined>(undefined);
  const playedDictationFillRef = useRef<
    { draft: string; caretOffset: number } | undefined
  >(undefined);
  useLayoutEffect(() => {
    if (
      !dictationFill ||
      dictationFill === playedDictationFillRef.current ||
      draft !== dictationFill.draft
    ) {
      return;
    }
    playedDictationFillRef.current = dictationFill;
    const editor = shellRef.current?.querySelector<HTMLElement>('[role="textbox"]');
    if (!editor) return;
    editor.focus({ preventScroll: true });
    caretHandleRef.current?.placeCaret(dictationFill.caretOffset);
    editor.scrollTop = editor.scrollHeight;
  }, [dictationFill, draft]);
  useLayoutEffect(() => {
    if (!fill || fill === playedFillRef.current || draft !== fill.draft) return;
    playedFillRef.current = fill;
    const editor = shellRef.current?.querySelector<HTMLElement>('[role="textbox"]');
    if (!editor) return;
    // The rich editor has committed the draft before this effect. Continue from
    // the end of the written text, as if it had been typed, and show it.
    editor.focus({ preventScroll: true });
    const range = editor.ownerDocument.createRange();
    range.selectNodeContents(editor);
    range.collapse(false);
    const selection = editor.ownerDocument.getSelection();
    selection?.removeAllRanges();
    selection?.addRange(range);
    editor.scrollTop = editor.scrollHeight;
  }, [draft, fill]);

  const modeOf = mode && `${mode.id}:${mode.about ?? ""}`;
  useEffect(() => {
    if (modeOf)
      shellRef.current
        ?.querySelector<HTMLElement>('.comma-chat-composer [role="textbox"]')
        ?.focus({ preventScroll: true });
  }, [modeOf]);

  const acceptedSuggestionRef = useRef<{
    editor: HTMLElement;
    text: string;
    at: number;
  } | null>(null);
  useLayoutEffect(() => {
    const accepted = acceptedSuggestionRef.current;
    if (!accepted) return;
    acceptedSuggestionRef.current = null;
    const { editor, text, at } = accepted;
    if (draft !== text || editor.ownerDocument.activeElement !== editor) return;
    // The rich editor has committed the controlled draft before this effect.
    const range = editor.ownerDocument.createRange();
    range.selectNodeContents(editor);
    range.collapse(false);
    const selection = editor.ownerDocument.getSelection();
    selection?.removeAllRanges();
    selection?.addRange(range);
    return animateSuggestionAcceptance(editor, at);
  }, [draft]);

  // Cmd/Ctrl+Enter is an alternate submit gesture. It uses the same direct
  // Conversation send path as the button and plain Enter.
  const handleComposerKeyDown = (event: KeyboardEvent<HTMLElement>) => {
    if (event.defaultPrevented || disabled || isImeKeyEvent(event.nativeEvent)) return;
    if (
      mode &&
      (event.key === "Escape" || (event.key === "Backspace" && draft === "")) &&
      !event.metaKey &&
      !event.ctrlKey &&
      !event.altKey
    ) {
      event.preventDefault();
      event.stopPropagation();
      mode.onLeave();
      return;
    }
    const offered = mode ? mode.offer : suggestion;
    if (
      (event.key === "Tab" || event.key === "ArrowRight") &&
      !event.shiftKey &&
      !event.altKey &&
      !event.metaKey &&
      !event.ctrlKey &&
      draft === "" &&
      offered
    ) {
      event.preventDefault();
      acceptedSuggestionRef.current = {
        editor: event.currentTarget,
        text: offered,
        // The wave's schedule counts from the key press.
        at: event.timeStamp,
      };
      onDraftChange(offered);
      if (!mode) onAcceptSuggestion?.();
      return;
    }
    if (event.key !== "Enter" || !(event.metaKey || event.ctrlKey)) return;
    if (event.altKey || event.shiftKey) return;
    event.preventDefault();
    submit(draft);
  };

  const {
    attachPress: handleAttachPress,
    fileInput,
    transferFiles: handleTransferredFiles,
  } = useFileIntake({ onAttachFiles, onPickAttachments });

  // A Drive file chosen through "@" is attached the way a picked file is:
  // its bytes are read, then take the same intake as a drop or a paste. A
  // file the node cannot hand over says so instead of attaching nothing.
  const attachDriveFile = useCallback(
    async (entry: ComposerDriveMentionItem) => {
      try {
        const blob = await entry.read();
        onAttachFiles?.([{ data: blob, name: entry.file.name, size: blob.size }]);
      } catch (error) {
        toast.error(
          () => messages.chat_menu_drive_attach_failed({ name: entry.file.name }),
          {
            description: () => coreErrorMessage(error),
            id: driveAttachErrorToastId,
            testId: "chat-drive-attach-error",
          }
        );
      }
    },
    [driveAttachErrorToastId, messages, onAttachFiles]
  );

  const skillMenuLabel = controlCommandsEnabled
    ? messages.chat_command_menu()
    : messages.chat_skill_menu();
  const skillMenuGroupLabel = messages.chat_skill_menu_group();
  const mentionMenuLabel = messages.chat_mention_menu();
  const addGroupLabel = messages.chat_menu_add_group();
  const addFilesLabel = messages.chat_menu_add_files_or_folders();
  const tasksGroupLabel = messages.chat_menu_tasks_group();
  const tasksViewMoreLabel = messages.chat_menu_tasks_view_more();
  const tasksSearchLabel = messages.chat_menu_tasks_search();
  const tasksEmptyLabel = messages.chat_menu_tasks_empty();
  const routinesGroupLabel = messages.chat_menu_routines_group();
  const pluginsGroupLabel = messages.chat_plugin_menu_group();
  const modelsGroupLabel = messages.chat_menu_models_group();
  const peopleGroupLabel = messages.nav_people();
  const requestsGroupLabel = messages.chat_menu_requests_group();
  const sharesGroupLabel = messages.chat_menu_shares_group();
  const requestsHint = messages.chat_menu_requests_hint();
  const sharesHint = messages.chat_menu_shares_hint();
  const workerGroupLabel = messages.chat_menu_worker_group();
  const effortLabel = messages.settings_providers_picker_effort();
  const defaultEffortLabel = messages.settings_providers_picker_default_effort();
  const noResultsLabel = messages.ui_ai_menu_no_results();
  const slackChannelsGroupLabel = messages.chat_menu_slack_channels_group();
  const slackDmsGroupLabel = messages.chat_menu_slack_dms_group();
  const slackChannelsLabel = messages.chat_menu_slack_channels();
  const slackDmsLabel = messages.chat_menu_slack_dms();
  const slackSearchLabel = messages.chat_menu_slack_search();
  const slackWholeChannelLabel = messages.chat_menu_slack_whole_channel();
  const slackChannelMembersLabel = messages.chat_menu_slack_channel_members();
  const slackEmptyLabel = messages.chat_menu_slack_empty();
  const driveGroupLabel = messages.nav_drive();
  const driveViewMoreLabel = messages.chat_menu_drive_view_more();
  const driveSearchLabel = messages.chat_menu_drive_search();
  const driveEmptyLabel = messages.chat_menu_drive_empty();
  const driveNoResultsLabel = messages.chat_menu_drive_no_results();
  const canAttach = Boolean(onAttachFiles || onPickAttachments);
  const menuRegistrations = useMemo<AiInputMenuRegistration[]>(() => {
    const registrations: AiInputMenuRegistration[] = [];

    // Always registered: "/" with no configured skills answers with the
    // panel's "No results" state instead of silently ignoring the keystroke.
    registrations.push({
      id: "skills",
      trigger: "/",
      label: skillMenuLabel,
      maxItems: Number.POSITIVE_INFINITY,
      groups: [
        {
          id: "tool-commands",
          label: messages.chat_tool_commands_group(),
          items: toolCommands.flatMap(
            ({ describe, icon, label: getLabel, skillId }) => {
              const label = getLabel(messages, locale);
              // New widget stands before New task, also where that skill is not there.
              const here: AiInputMenuItem[] =
                ownCommand && skillId === "new-task"
                  ? [
                      {
                        id: ownCommand.id,
                        label: ownCommand.label,
                        description: ownCommand.description,
                        searchText: ownCommand.id,
                        icon: ownCommand.icon,
                        descriptionPlacement: "inline",
                        action: ownCommand.run,
                      },
                    ]
                  : [];
              const skill = skills.find((entry) => entry.skill_id === skillId);
              if (!skill || excludedLocations.has(skill.location)) return here;
              here.push({
                id: skill.skill_id,
                label,
                description: describe(messages),
                searchText: `${skill.skill_id} ${skillId === "mini-app-builder" ? "new-app new app" : skillId.replaceAll("-", " ")}`,
                icon,
                tokenVariant: "command",
                descriptionPlacement: "inline",
                plainText: `/${skill.skill_id}`,
                data: { location: skill.location },
              });
              return here;
            }
          ),
        },
        ...(controlCommandsEnabled
          ? [
              {
                id: "salix-commands",
                label: messages.chat_control_commands_group(),
                items: (
                  [
                    ["status", messages.chat_command_status(), "status"],
                    ["compact", messages.chat_command_compact(), "compact"],
                    ["help", messages.chat_command_help(), "help"],
                    ["ls", messages.chat_command_ls(), "ls /"],
                    ["cat", messages.chat_command_cat(), "cat /path/to/file"],
                  ] as const
                ).map(([command, description, body]) => ({
                  id: `salix-${command}`,
                  label: `/${command}`,
                  description,
                  descriptionPlacement: "inline" as const,
                  searchText: `salix-command ${command}`,
                  insertText: `<salix-command>${body}</salix-command>`,
                })),
              },
            ]
          : []),
        {
          id: "workspace-skills",
          label: skillMenuGroupLabel,
          // Miniskills (`per-message`) attach automatically per message, so
          // the menu lists only skills a person picks.
          items: skills
            .filter(
              (skill) =>
                skill.activation !== "per-message" &&
                !toolCommandSkillIds.has(skill.skill_id) &&
                !excludedLocations.has(skill.location)
            )
            .map((skill) => ({
              id: skill.skill_id,
              label: skill.name,
              description: skill.description || skill.location,
              searchText: skill.skill_id,
              icon: <CubeIcon className="size-4!" />,
              descriptionPlacement: "inline",
              plainText: `/${skill.skill_id}`,
              data: { location: skill.location },
            })),
        },
      ],
    });

    const mentionGroups: AiInputMenuGroup[] = [];
    // Menu order is this push order: Add, Models, People, Tasks, Routines, Plugins, Drive.
    if (canAttach) {
      mentionGroups.push({
        id: "add",
        label: addGroupLabel,
        items: [
          {
            id: "add-files-or-folders",
            label: addFilesLabel,
            icon: <PaperclipIcon />,
            keywords: addFilesKeywords,
            action: () => {
              void handleAttachPress?.();
            },
          },
        ],
      });
    }
    if (workerMention)
      mentionGroups.push({
        id: "worker",
        label: workerGroupLabel,
        items: [
          {
            id: "worker:comma",
            label: "Comma",
            icon: (
              <svg
                aria-hidden
                className="size-4 text-primary"
                fill="currentColor"
                viewBox="0 0 20 20"
              >
                <path d={commaProductMarkPathData} />
              </svg>
            ),
            plainText: "@Comma",
            data: { kind: "worker" },
          },
        ],
      });
    // In the Router chat, a model named starts a Task with it and the rest of the message.
    if (
      mentionSources?.models.items.length ||
      mentionSources?.models.status === "loading"
    ) {
      mentionGroups.push({
        ...modelMentionMenu(mentionSources.models.items, {
          modelsGroupLabel,
          effortLabel,
          defaultEffortLabel,
          noResultsLabel,
        }),
        status: mentionSources.models.status,
      });
    }
    // In the Router chat, People collapses collaboration and Task requests into one row per person;
    // picking someone with both opens a second level to choose Collaborate or Request their Comma.
    if (mentionSources) {
      const peopleStatus =
        mentionSources.shares?.status === "loading" ||
        mentionSources.requests.status === "loading"
          ? "loading"
          : "ready";
      const peopleGroup = peopleMentionMenu(
        mentionSources.shares?.items ?? [],
        mentionSources.requests.items,
        {
          peopleGroupLabel,
          collaborateLabel: sharesGroupLabel,
          collaborateHint: sharesHint,
          requestLabel: requestsGroupLabel,
          requestHint: requestsHint,
          noResultsLabel,
        },
        (person) => (
          <RequestPersonAvatar
            email={person.email}
            name={person.name}
            source={person.avatar}
          />
        )
      );
      if (peopleGroup.items.length > 0 || peopleStatus === "loading") {
        mentionGroups.push({
          ...peopleGroup,
          status: peopleStatus,
        });
      }
    }
    const slackMenu =
      mentionSources?.slack &&
      (mentionSources.slack.channels.length > 0 ||
        mentionSources.slack.people.length > 0)
        ? buildSlackMentionMenu(
            mentionSources.slack,
            {
              channelsGroup: slackChannelsGroupLabel,
              dmsGroup: slackDmsGroupLabel,
              channels: slackChannelsLabel,
              dms: slackDmsLabel,
              wholeChannel: slackWholeChannelLabel,
              channelMembers: slackChannelMembersLabel,
              search: slackSearchLabel,
              empty: slackEmptyLabel,
              noResults: noResultsLabel,
            },
            <PluginMentionIcon brand="slack" id={SLACK_PLUGIN_ID} name="Slack" />,
            (person) => (
              <RequestPersonAvatar
                name={person.name}
                source={
                  person.avatarRef
                    ? { source: "link-preview-avatar", ref: person.avatarRef }
                    : undefined
                }
              />
            ),
            mentionSources.slackChannelMembers,
            mentionSources.openSlackChannel
          )
        : null;
    // A shared task's "@" names its Worker alone: the account's own Tasks, Routines, Plugins and Drive are no one
    // else's there.
    if (mentionSources && !workerMention) {
      const taskMenuItems: AiInputMenuItem[] = mentionSources.tasks.items.map(
        (task) => ({
          id: `task:${task.conversationId}`,
          label: task.title,
          // The menu names each Task's status; only the Task's own views turn.
          icon: taskStatusIcon(task.statusBucket, { spins: false }),
          tokenLabel: task.title,
          plainText: taskMentionPlainText(task.title, task.conversationId),
          data: { kind: "task", conversationId: task.conversationId },
        })
      );
      mentionGroups.push(
        {
          id: "tasks",
          label: tasksGroupLabel,
          status: mentionSources.tasks.status,
          limit: TASK_MENU_LIMIT,
          items: taskMenuItems,
          browse: {
            whenOverflow: true,
            label: tasksViewMoreLabel,
            title: tasksGroupLabel,
            searchPlaceholder: tasksSearchLabel,
            emptyLabel: tasksEmptyLabel,
            noResultsLabel,
            groups: [{ id: "tasks/all", items: taskMenuItems }],
          },
        },
        {
          id: "routines",
          label: routinesGroupLabel,
          status: mentionSources.routines.status,
          items: mentionSources.routines.items.map((routine) => ({
            id: `routine:${routine.id}`,
            label: routine.label,
            icon: <RoutineMentionIcon routine={routine} />,
            tokenLabel: routine.label,
            plainText:
              routine.kind === "link"
                ? linkMentionPlainText(routine.label, routine.href)
                : taskMentionPlainText(routine.label, routine.conversationId),
            data:
              routine.kind === "link"
                ? { kind: "routine-link", href: routine.href }
                : { kind: "task", conversationId: routine.conversationId },
          })),
        },
        {
          id: "plugins",
          label: pluginsGroupLabel,
          status: mentionSources.plugins.status,
          items: mentionSources.plugins.items.map((plugin) => ({
            ...(plugin.id === SLACK_PLUGIN_ID && slackMenu
              ? { browse: slackMenu.rowBrowse }
              : {}),
            id: `plugin:${plugin.id}`,
            label: plugin.name,
            icon: (
              <PluginMentionIcon
                brand={plugin.brand}
                id={plugin.id}
                name={plugin.name}
              />
            ),
            tokenLabel: plugin.name,
            plainText: `@${plugin.id}`,
            data: { kind: "plugin", pluginId: plugin.id },
            ...(plugin.summary ? { keywords: [plugin.summary] } : {}),
          })),
        }
      );
      if (slackMenu) mentionGroups.push(...slackMenu.groups);
    }
    // Drive rows attach, so the section exists only where an attachment can
    // land. The menu shows the newest files; the whole tree, one section per
    // folder with its newest file first, sits behind "View more".
    if (mentionSources && onAttachFiles && !workerMention) {
      const driveRow = (
        entry: ComposerDriveMentionItem,
        description: string
      ): AiInputMenuItem => ({
        id: `drive:${entry.file.id}`,
        label: entry.file.name,
        description,
        icon: <DriveFileIcon file={entry.file} size="sm" />,
        keywords: [entry.location],
        action: () => {
          void attachDriveFile(entry);
        },
      });
      const now = uiClock.now();
      mentionGroups.push({
        id: "drive",
        label: driveGroupLabel,
        status: mentionSources.drive.status,
        prefiltered: !!mentionSources.drive.prefiltered,
        limit: DRIVE_MENU_LIMIT,
        items: [
          ...(mentionSources.drive.error
            ? [
                {
                  id: "drive:retry",
                  label: driveRetryLabel,
                  keepMenuOpen: true,
                  description: mentionSources.drive.error,
                  action: () => mentionSources.drive.retry?.(),
                },
              ]
            : []),
          ...mentionSources.drive.items.map((entry) => driveRow(entry, entry.location)),
        ],
        browse: {
          label: driveViewMoreLabel,
          title: driveGroupLabel,
          searchPlaceholder: driveSearchLabel,
          emptyLabel: driveEmptyLabel,
          noResultsLabel: driveNoResultsLabel,
          onQueryChange: mentionSources.drive.browse?.onQueryChange,
          onLoadMore: mentionSources.drive.browse?.more
            ? mentionSources.drive.browse.loadMore
            : undefined,
          loadingMore: mentionSources.drive.browse?.loadingMore,
          status: mentionSources.drive.browse?.status,
          error: mentionSources.drive.browse?.error,
          onRetry: mentionSources.drive.browse?.retry,
          retryLabel: driveRetryLabel,
          prefiltered: !!mentionSources.drive.browse,
          groups: driveMentionSections(
            mentionSources.drive.browse?.items ?? mentionSources.drive.items
          ).map((section) => ({
            id: `drive/${section.id}`,
            label: section.label,
            items: section.items.map((entry) =>
              driveRow(entry, formatRelativeDate(entry.file.modifiedAt, locale, now))
            ),
          })),
        },
      });
    }
    if (mentionGroups.length > 0) {
      registrations.push({
        id: MENTION_MENU_ID,
        trigger: "@",
        onQueryChange: mentionSources?.drive.onMenuQueryChange,
        label: mentionMenuLabel,
        maxItems: Number.POSITIVE_INFINITY,
        groups: mentionGroups,
      });
    }

    return registrations;
  }, [
    addFilesLabel,
    addGroupLabel,
    attachDriveFile,
    canAttach,
    ownCommand,
    driveRetryLabel,
    driveEmptyLabel,
    driveGroupLabel,
    driveNoResultsLabel,
    driveSearchLabel,
    driveViewMoreLabel,
    excludedLocations,
    handleAttachPress,
    locale,
    mentionMenuLabel,
    mentionSources,
    onAttachFiles,
    pluginsGroupLabel,
    slackChannelMembersLabel,
    slackChannelsGroupLabel,
    slackChannelsLabel,
    slackWholeChannelLabel,
    slackEmptyLabel,
    slackDmsGroupLabel,
    slackDmsLabel,
    slackSearchLabel,
    modelsGroupLabel,
    peopleGroupLabel,
    requestsGroupLabel,
    requestsHint,
    sharesGroupLabel,
    sharesHint,
    workerGroupLabel,
    workerMention,
    effortLabel,
    defaultEffortLabel,
    noResultsLabel,
    routinesGroupLabel,
    controlCommandsEnabled,
    messages,
    skillMenuGroupLabel,
    skillMenuLabel,
    skills,
    tasksEmptyLabel,
    tasksGroupLabel,
    tasksSearchLabel,
    tasksViewMoreLabel,
  ]);

  const modeSlot = <ComposerModeSlot mode={mode} />;

  return (
    <div
      ref={shellRef}
      className="comma-chat-composer-shell"
      data-composer-mode={mode?.id}
      data-placeholder-turning={mode?.turning || undefined}
      data-compact-multiline={compactExpanded ? "true" : undefined}
    >
      {fileInput}
      {draftVideoHolders}
      <ComposerVeil
        composer={shellRef}
        onLeave={mode?.onLeave}
        open={mode !== undefined}
      />
      {modeHost === undefined
        ? modeSlot
        : modeHost
          ? createPortal(modeSlot, modeHost)
          : null}
      <AiInput
        attachLabel={messages.chat_add_attachment()}
        attachments={aiAttachments}
        caretHandleRef={caretHandleRef}
        className="comma-chat-composer"
        clipboard={nativePlatformClipboard}
        disabled={disabled}
        menuRegistrations={menuRegistrations}
        onKeyDown={handleComposerKeyDown}
        onSubmit={submit}
        onValueChange={onDraftChange}
        richValueFromText={richValueFromText}
        {...(handleAttachPress ? { onAttachPress: handleAttachPress } : {})}
        {...(handleTransferredFiles
          ? {
              ...(surfaceDropActive === undefined
                ? { onDropFiles: handleTransferredFiles }
                : { surfaceDropActive }),
              onPasteFiles: handleTransferredFiles,
            }
          : {})}
        {...(onPasteSnippet ? { onPasteText: handlePasteText } : {})}
        placeholder={
          mode?.placeholder ??
          (draft === "" && !disabled ? suggestion : undefined) ??
          placeholder ??
          messages.chat_composer_placeholder()
        }
        richText
        sendLabel={sendLabel ?? messages.chat_send_message()}
        showAttachButton={handleAttachPress !== undefined || keepAttachSlot}
        showVoiceButton={showVoiceButton}
        {...(showVoiceButton
          ? {
              onVoiceCancel: dictation.cancel,
              onVoiceConfirm: dictation.confirm,
              onVoicePress: dictation.start,
              voicePending: dictation.pending,
              voicePhase: dictation.phase,
              ...(dictation.voiceLevel !== undefined
                ? { voiceLevel: dictation.voiceLevel }
                : {}),
              ...(dictation.liveTranscript !== undefined
                ? { voiceTranscript: dictation.liveTranscript }
                : {}),
            }
          : {})}
        {...(size ? { size } : {})}
        submitDisabled={effectiveSubmitDisabled}
        submitPending={submitPending}
        toolbarLeading={toolbarLeading}
        {...(variant === "compact"
          ? {
              onLayoutHeightChange: reportCompactLayout,
              size: "small" as const,
              textareaMeasurementWidthMode: "narrowest" as const,
            }
          : {})}
        value={draft}
      />
    </div>
  );
});

function ComposerModeSlot({ mode }: { mode: ComposerMode | undefined }) {
  const [kept, setKept] = useState<ComposerMode | undefined>(mode);
  const outerRef = useRef<HTMLDivElement>(null);
  const innerRef = useRef<HTMLDivElement>(null);
  const exitAnimRef = useRef<(() => void) | undefined>(undefined);
  const reopenAnimRef = useRef<(() => void) | undefined>(undefined);
  const interruptSnapshotRef = useRef<AgentSurfaceSnapshot | undefined>(undefined);
  const leaving = mode === undefined && kept !== undefined;

  useEffect(
    () => () => {
      reopenAnimRef.current?.();
      reopenAnimRef.current = undefined;
    },
    []
  );

  useLayoutEffect(() => {
    const outer = outerRef.current;
    const inner = innerRef.current;
    if (mode !== undefined) {
      if (reopenAnimRef.current) {
        if (!interruptSnapshotRef.current && outer && !isReducedMotionEnabled()) {
          interruptSnapshotRef.current = readAgentSurfaceSnapshot(outer, inner);
        }
        reopenAnimRef.current();
        reopenAnimRef.current = undefined;
      }
      if (kept !== mode) {
        setKept(mode);
        return undefined;
      }
      if (interruptSnapshotRef.current && outer && !isReducedMotionEnabled()) {
        const snap = interruptSnapshotRef.current;
        interruptSnapshotRef.current = undefined;
        let cancel: (() => void) | undefined;
        cancel = animateAgentSurfaceReopen(outer, inner, snap, () => {
          if (reopenAnimRef.current === cancel) {
            reopenAnimRef.current = undefined;
          }
        });
        reopenAnimRef.current = cancel;
      } else {
        interruptSnapshotRef.current = undefined;
      }
      return undefined;
    }
    if (kept === undefined) return undefined;
    let fromSnap: AgentSurfaceSnapshot | undefined;
    if (reopenAnimRef.current) {
      if (outer && !isReducedMotionEnabled()) {
        fromSnap = readAgentSurfaceSnapshot(outer, inner);
      }
      reopenAnimRef.current();
      reopenAnimRef.current = undefined;
    }
    interruptSnapshotRef.current = undefined;
    const canAnimateExit =
      Boolean(outer && typeof outer.animate === "function") &&
      !isReducedMotionEnabled();
    if (!canAnimateExit) {
      setKept(undefined);
      return undefined;
    }
    const cancelAnim = animateAgentSurfaceExit(outer!, inner, fromSnap);
    exitAnimRef.current = cancelAnim;
    const cancelTimer = uiClock.after(AGENT_CARD_FOLD_MS, () => {
      exitAnimRef.current = undefined;
      setKept(undefined);
    });
    return () => {
      cancelTimer();
      if (exitAnimRef.current === cancelAnim) {
        if (outer && !isReducedMotionEnabled()) {
          interruptSnapshotRef.current = readAgentSurfaceSnapshot(outer, inner);
        }
        exitAnimRef.current = undefined;
      }
      cancelAnim();
    };
  }, [kept, mode]);
  const shown = mode ?? kept;
  if (!shown) return null;
  return (
    <div
      className="comma-composer-mode"
      data-leaving={leaving ? "" : undefined}
      data-testid={`composer-mode-${shown.id}`}
      ref={outerRef}
    >
      <div className="comma-composer-mode-inner" ref={innerRef}>
        {shown.head}
      </div>
    </div>
  );
}
