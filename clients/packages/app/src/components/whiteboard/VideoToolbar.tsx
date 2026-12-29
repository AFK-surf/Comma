/**
 * The light floating toolbar above a selected video (`whiteboard-contract.md` v6 §7.4).
 *
 * Three zones, same studio geometry as FloatingToolbar (12px outer radius, 4px
 * padding, 8px concentric buttons, 16px centered 0.5px hairlines):
 * `[Quick edit] [Video editor] │ [Extract frame] [Download] [Send] │ [···]`.
 * Playback, trim, split, speed, loop and mute live in the bottom VideoEditorBar.
 */

import { useCommaMessages } from "@comma/i18n/react";
import { Button } from "@comma/ui/components/Button";
import {
  BubblePlusIcon,
  CameraIcon,
  CopyIcon,
  DownloadIcon,
  MoreHorizontalIcon,
  PauseIcon,
  PlayIcon,
  ResetIcon,
  SendIcon,
  TrashCanIcon,
  VideoIcon,
} from "@comma/ui/components/icons";
import {
  Menu,
  MenuItem,
  MenuPopover,
  MenuSeparator,
  MenuTrigger,
  menuCompactClasses,
} from "@comma/ui/components/menu";
import { Tooltip } from "@comma/ui/components/tooltip";
import { cx } from "@comma/ui/components/utils";
import {
  memo,
  useEffect,
  useRef,
  useState,
  type FormEvent,
  type KeyboardEvent,
  type ReactNode,
  type RefObject,
} from "react";
import {
  computeFloatingToolbarPosition,
  quickEditPlacement,
  type FloatingToolbarAnchor,
} from "./FloatingToolbar";
import {
  whiteboardFloatingSurfaceClasses,
  whiteboardRaisedShadowClasses,
  whiteboardToolbarButtonFocusClasses,
} from "./WhiteboardChrome";

/** Below this canvas width the labelled actions collapse to icons with tooltips. */
export const VIDEO_TOOLBAR_COMPACT_WIDTH = 420;
/** Width of the full bar before it is measured. */
const VIDEO_TOOLBAR_ESTIMATED_WIDTH = 340;

function ToolbarDivider() {
  return (
    <span
      aria-hidden
      className="mx-xs h-4 w-[length:var(--border-width-0-5)] shrink-0 self-center bg-border-primary"
    />
  );
}

const VIDEO_TOOLBAR_IDLE_BUTTON_CLASSES =
  "text-secondary [--comma-button-hover-bg:var(--color-bg-secondary-hover)] [--comma-button-hover-fg:var(--color-text-primary)] hover:bg-secondary-hover hover:text-primary active:bg-quaternary";

const VIDEO_TOOLBAR_ACTIVE_BUTTON_CLASSES =
  "bg-quaternary font-medium text-primary [--comma-button-hover-bg:var(--color-bg-quaternary)] [--comma-button-hover-fg:var(--color-text-primary)] hover:bg-quaternary";

function VideoToolbarAction({
  label,
  icon,
  showLabel,
  isDisabled,
  active,
  testId,
  onPress,
}: {
  label: string;
  icon: ReactNode;
  showLabel: boolean;
  isDisabled: boolean;
  active?: boolean;
  testId: string;
  onPress: () => void;
}) {
  const className = cx(
    "shrink-0 rounded-md",
    whiteboardToolbarButtonFocusClasses,
    showLabel && "text-sm",
    active === true
      ? VIDEO_TOOLBAR_ACTIVE_BUTTON_CLASSES
      : VIDEO_TOOLBAR_IDLE_BUTTON_CLASSES
  );
  const pressed = active === undefined ? {} : { "aria-pressed": active };
  if (showLabel) {
    return (
      <Button
        hierarchy="tertiary-gray"
        size="medium"
        isDisabled={isDisabled}
        iconLeading={icon}
        className={className}
        data-testid={testId}
        {...pressed}
        onPress={onPress}
      >
        {label}
      </Button>
    );
  }
  return (
    <Tooltip content={label} placement="top">
      <Button
        hierarchy="tertiary-gray"
        size="medium"
        iconOnly
        isDisabled={isDisabled}
        iconLeading={icon}
        className={className}
        aria-label={label}
        data-testid={testId}
        {...pressed}
        onPress={onPress}
      />
    </Tooltip>
  );
}

export interface VideoToolbarProps {
  portalScopeId?: string | undefined;
  outerRef?: RefObject<HTMLDivElement | null> | undefined;
  anchor: FloatingToolbarAnchor;
  isPlaying: boolean;
  isEditorOpen: boolean;
  isTrimmed: boolean;
  hideAiActions?: boolean | undefined;
  canExtractFrame?: boolean | undefined;
  canSendToChat?: boolean | undefined;
  canEditVideo?: boolean | undefined;
  isExporting?: boolean | undefined;
  isBusy?: boolean | undefined;
  onBarWidthChange?: ((width: number) => void) | undefined;
  onQuickEditClose?: (() => void) | undefined;
  onQuickEdit: (prompt: string) => void;
  onToggleEditor: () => void;
  onTogglePlay: () => void;
  onExtractFrame: () => void;
  onDownload: () => void;
  onSendToChat: () => void;
  onDuplicate: () => void;
  onResetTrim: () => void;
  onDelete: () => void;
}

export const VideoToolbar = memo(function VideoToolbar({
  outerRef,
  anchor,
  isPlaying,
  isEditorOpen,
  isTrimmed,
  hideAiActions = false,
  canExtractFrame = true,
  canSendToChat = true,
  canEditVideo = true,
  isExporting = false,
  isBusy = false,
  onBarWidthChange,
  onQuickEditClose,
  onQuickEdit,
  onToggleEditor,
  onTogglePlay,
  onExtractFrame,
  onDownload,
  onSendToChat,
  onDuplicate,
  onResetTrim,
  onDelete,
  portalScopeId,
}: VideoToolbarProps) {
  const messages = useCommaMessages();
  const [quickEditOpen, setQuickEditOpen] = useState(false);
  const [prompt, setPrompt] = useState("");
  const inputRef = useRef<HTMLInputElement | null>(null);
  const barRef = useRef<HTMLDivElement | null>(null);
  const onBarWidthChangeRef = useRef(onBarWidthChange);
  onBarWidthChangeRef.current = onBarWidthChange;
  const [measuredWidth, setMeasuredWidth] = useState(VIDEO_TOOLBAR_ESTIMATED_WIDTH);
  const compact = anchor.viewportW < VIDEO_TOOLBAR_COMPACT_WIDTH;

  useEffect(() => {
    const el = barRef.current;
    if (!el) return undefined;
    const report = (w: number) => {
      const next = Math.ceil(w);
      if (next > 0) {
        setMeasuredWidth(next);
        onBarWidthChangeRef.current?.(next);
      }
    };
    if (typeof ResizeObserver !== "undefined") {
      const ro = new ResizeObserver((entries) => {
        const entry = entries[0];
        if (entry)
          report(entry.borderBoxSize?.[0]?.inlineSize ?? entry.contentRect.width);
      });
      ro.observe(el);
      return () => ro.disconnect();
    }
    report(VIDEO_TOOLBAR_ESTIMATED_WIDTH);
    return undefined;
  }, [compact]);

  useEffect(() => {
    if (quickEditOpen) inputRef.current?.focus();
  }, [quickEditOpen]);

  const { left: clampedLeft, top: clampedTop } = computeFloatingToolbarPosition(
    anchor,
    measuredWidth
  );

  const closeQuickEdit = (restoreFocus: boolean) => {
    setQuickEditOpen(false);
    if (restoreFocus) onQuickEditClose?.();
  };

  const handleQuickEditKeyDown = (e: KeyboardEvent<HTMLElement>) => {
    if (e.key === "Escape") {
      if (e.nativeEvent.isComposing || e.keyCode === 229) return;
      e.preventDefault();
      e.stopPropagation();
      closeQuickEdit(true);
    }
  };

  const handleQuickEditSubmit = (e: FormEvent) => {
    e.preventDefault();
    const trimmed = prompt.trim();
    if (!trimmed) return;
    onQuickEdit(trimmed);
    setPrompt("");
    closeQuickEdit(true);
  };

  const playLabel = isPlaying
    ? messages.whiteboard_video_pause()
    : messages.whiteboard_video_play();
  const downloadLabel = isExporting
    ? messages.whiteboard_video_exporting()
    : messages.whiteboard_download();

  return (
    <div
      ref={outerRef}
      className="group pointer-events-auto absolute z-20 flex flex-col items-center"
      data-testid="whiteboard-video-toolbar"
      data-quick-edit={quickEditPlacement(clampedTop)}
      style={{
        left: `${clampedLeft}px`,
        top: `${clampedTop}px`,
        transform: "translateX(-50%)",
      }}
      onPointerDown={(e) => e.stopPropagation()}
    >
      <div
        ref={barRef}
        className={cx(
          "flex h-9 flex-nowrap items-center gap-0.5 rounded-xl p-xs whitespace-nowrap",
          whiteboardFloatingSurfaceClasses,
          whiteboardRaisedShadowClasses
        )}
        style={{ maxWidth: `${Math.max(180, anchor.viewportW - 24)}px` }}
        role="toolbar"
        aria-label={messages.whiteboard_toolbar_aria()}
      >
        {/* Zone 1: Quick edit, Video editor */}
        {!hideAiActions ? (
          <VideoToolbarAction
            label={messages.whiteboard_quick_edit()}
            icon={<BubblePlusIcon />}
            showLabel={!compact}
            isDisabled={isBusy}
            active={quickEditOpen}
            testId="whiteboard-action-quick-edit"
            onPress={() => setQuickEditOpen((v) => !v)}
          />
        ) : null}
        <VideoToolbarAction
          label={messages.whiteboard_video_editor()}
          icon={<VideoIcon />}
          showLabel={!compact}
          isDisabled={isBusy}
          active={isEditorOpen}
          testId="whiteboard-video-editor-toggle"
          onPress={onToggleEditor}
        />

        <ToolbarDivider />

        {/* Zone 2: Extract frame, Download, Send to chat */}
        {canExtractFrame ? (
          <VideoToolbarAction
            label={messages.whiteboard_video_extract_frame()}
            icon={<CameraIcon />}
            showLabel={false}
            isDisabled={isBusy}
            testId="whiteboard-video-extract-frame"
            onPress={onExtractFrame}
          />
        ) : null}
        <VideoToolbarAction
          label={downloadLabel}
          icon={<DownloadIcon />}
          showLabel={false}
          isDisabled={isBusy || isExporting}
          testId="whiteboard-action-download"
          onPress={onDownload}
        />
        {canSendToChat ? (
          <VideoToolbarAction
            label={
              isExporting
                ? messages.whiteboard_video_exporting()
                : messages.whiteboard_send_to_chat()
            }
            icon={<SendIcon />}
            showLabel={false}
            isDisabled={isBusy || isExporting}
            testId="whiteboard-action-send-to-chat"
            onPress={onSendToChat}
          />
        ) : null}

        <ToolbarDivider />

        {/* Zone 3: Overflow */}
        <MenuTrigger>
          <Tooltip content={messages.whiteboard_more_actions()} placement="top">
            <Button
              hierarchy="tertiary-gray"
              size="medium"
              iconOnly
              isDisabled={isBusy}
              iconLeading={<MoreHorizontalIcon />}
              className={cx(
                "shrink-0 rounded-md",
                VIDEO_TOOLBAR_IDLE_BUTTON_CLASSES,
                whiteboardToolbarButtonFocusClasses
              )}
              aria-label={messages.whiteboard_more_actions()}
              data-testid="whiteboard-action-more"
            />
          </Tooltip>
          <MenuPopover
            placement="bottom end"
            offset={8}
            data-whiteboard-portal={portalScopeId}
          >
            <Menu
              aria-label={messages.whiteboard_more_actions()}
              className={menuCompactClasses}
              onAction={(key) => {
                if (key === "play") onTogglePlay();
                else if (key === "duplicate") onDuplicate();
                else if (key === "reset-trim") onResetTrim();
                else if (key === "delete") onDelete();
              }}
            >
              <MenuItem
                id="play"
                icon={isPlaying ? <PauseIcon /> : <PlayIcon />}
                shortcut="Space"
                textValue={playLabel}
              >
                {playLabel}
              </MenuItem>
              <MenuItem
                id="duplicate"
                icon={<CopyIcon />}
                shortcut="⌘D"
                textValue={messages.whiteboard_duplicate_node()}
              >
                {messages.whiteboard_duplicate_node()}
              </MenuItem>
              {canEditVideo && isTrimmed ? (
                <MenuItem
                  id="reset-trim"
                  icon={<ResetIcon />}
                  textValue={messages.whiteboard_video_reset_trim()}
                >
                  {messages.whiteboard_video_reset_trim()}
                </MenuItem>
              ) : null}
              <MenuSeparator />
              <MenuItem
                id="delete"
                icon={<TrashCanIcon />}
                tone="destructive"
                shortcut="⌫"
                textValue={messages.whiteboard_delete_node()}
              >
                {messages.whiteboard_delete_node()}
              </MenuItem>
            </Menu>
          </MenuPopover>
        </MenuTrigger>
      </div>

      {!hideAiActions && quickEditOpen ? (
        <form
          className={`absolute left-1/2 flex w-80 max-w-[calc(100vw-24px)] -translate-x-1/2 items-center gap-xs rounded-xl p-xs group-data-[quick-edit=above]:bottom-full group-data-[quick-edit=above]:mb-md group-data-[quick-edit=below]:top-full group-data-[quick-edit=below]:mt-md ${whiteboardFloatingSurfaceClasses} ${whiteboardRaisedShadowClasses}`}
          data-testid="whiteboard-quick-edit-form"
          data-whiteboard-quick-edit="true"
          onSubmit={handleQuickEditSubmit}
        >
          <input
            ref={inputRef}
            type="text"
            value={prompt}
            onChange={(e) => setPrompt(e.target.value)}
            onKeyDown={handleQuickEditKeyDown}
            placeholder={messages.whiteboard_quick_edit_placeholder()}
            className="h-8 min-w-0 flex-1 rounded-lg bg-transparent px-md text-sm text-primary outline-none placeholder:text-placeholder"
          />
          <Button
            type="submit"
            onKeyDown={handleQuickEditKeyDown}
            hierarchy="primary-gray"
            size="normal"
            className="rounded-lg"
            isDisabled={!prompt.trim() || isBusy}
          >
            {messages.whiteboard_apply()}
          </Button>
        </form>
      ) : null}
    </div>
  );
});
