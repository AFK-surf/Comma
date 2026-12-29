/**
 * Figma-style floating action toolbar anchored above the whiteboard selection.
 * Three groups split by hairlines: AI edits (quick edit, remove background,
 * upscale) | crop, download, send | the overflow menu. The WhiteboardPanel moves the outer element imperatively
 * from the engine's camera, so 240Hz positioning performs zero React renders.
 */

import { useCommaMessages } from "@comma/i18n/react";
import { Button } from "@comma/ui/components/Button";
import {
  BubblePlusIcon,
  CopyIcon,
  CropIcon,
  DownloadIcon,
  HdIcon,
  LayersTwoIcon,
  MoreHorizontalIcon,
  RemoveBackgroundIcon,
  ResetIcon,
  SendIcon,
  TrashCanIcon,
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
import { cx } from "@comma/ui/components/utils";
import type { WhiteboardEditAction } from "./engine/schema";
import {
  whiteboardFloatingSurfaceClasses,
  whiteboardRaisedShadowClasses,
  whiteboardToolbarButtonFocusClasses,
} from "./WhiteboardChrome";

export interface FloatingToolbarAnchor {
  /** Selection bounding box in canvas CSS pixels */
  x: number;
  y: number;
  w: number;
  h: number;
  viewportW: number;
  viewportH: number;
}

/** Top canvas margin and bottom space kept clear for the HUD dock. */
const TOOLBAR_TOP_INSET = 12;
const TOOLBAR_BOTTOM_INSET = 92;
const TOOLBAR_GAP_ABOVE_SELECTION = 66;

export function computeFloatingToolbarPosition(
  anchor: FloatingToolbarAnchor,
  measuredBarWidth: number
): { left: number; top: number } {
  const effectiveW = Math.min(measuredBarWidth, Math.max(180, anchor.viewportW - 24));
  const centerX = anchor.x + anchor.w * 0.5;
  const halfW = effectiveW * 0.5;
  const left = Math.max(halfW + 12, Math.min(anchor.viewportW - halfW - 12, centerX));
  const topAbove = anchor.y - TOOLBAR_GAP_ABOVE_SELECTION;
  const maxTop = Math.max(TOOLBAR_TOP_INSET, anchor.viewportH - TOOLBAR_BOTTOM_INSET);
  const top = Math.max(TOOLBAR_TOP_INSET, Math.min(maxTop, topAbove));
  return { left, top };
}

/** Height of the quick edit field and its gap to the bar. */
const QUICK_EDIT_SPACE = 48;

/**
 * Where the quick edit field opens for a bar at `top`: above the bar when it
 * fits within the canvas top margin, so it covers neither the selection nor its
 * neighbours; else below the bar.
 */
export function quickEditPlacement(top: number): "above" | "below" {
  return top - QUICK_EDIT_SPACE >= TOOLBAR_TOP_INSET ? "above" : "below";
}

/** Below this canvas width remove background and upscale drop their labels. */
export const TOOLBAR_COMPACT_WIDTH = 440;
/** Width of the full single-selection bar, before it is measured. */
const TOOLBAR_ESTIMATED_WIDTH = 425;

export interface FloatingToolbarProps {
  anchor: FloatingToolbarAnchor;
  selectedCount: number;
  canCrop: boolean;
  canResetCrop?: boolean | undefined;
  /** Hides AI editing actions (Quick edit, Remove BG, Upscale, Split layers) for External Email Guests. */
  hideAiActions?: boolean | undefined;
  /** Shows the "Send to Chat" button only when the host surface supports staging selections. */
  canSendToChat?: boolean | undefined;
  isBusy?: boolean | undefined;
  /** Monotonic token incremented when an external trigger (e.g. context menu) opens Quick edit. */
  quickEditRequestToken?: number | undefined;
  /** Called when Quick Edit closes via Escape or submit so the panel can reclaim keyboard focus. */
  onQuickEditClose?: (() => void) | undefined;
  portalScopeId?: string | undefined;
  outerRef?: RefObject<HTMLDivElement | null> | undefined;
  onBarWidthChange?: ((width: number) => void) | undefined;
  onEditAction: (action: WhiteboardEditAction, prompt?: string) => void;
  onStartCrop: () => void;
  onResetCrop?: (() => void) | undefined;
  onDuplicate?: (() => void) | undefined;
  onDelete?: (() => void) | undefined;
  onDownload: () => void;
  onSendToChat: () => void;
}

/** A 16px hairline centred between groups; it never runs edge to edge. */
function ToolbarDivider() {
  return (
    <span
      aria-hidden
      className="mx-xs h-4 w-[length:var(--border-width-0-5)] shrink-0 self-center bg-border-primary"
    />
  );
}

const TOOLBAR_IDLE_BUTTON_CLASSES =
  "text-secondary [--comma-button-hover-bg:var(--color-bg-secondary-hover)] [--comma-button-hover-fg:var(--color-text-primary)] hover:bg-secondary-hover hover:text-primary active:bg-quaternary";

const TOOLBAR_ACTIVE_BUTTON_CLASSES =
  "bg-quaternary font-medium text-primary [--comma-button-hover-bg:var(--color-bg-quaternary)] [--comma-button-hover-fg:var(--color-text-primary)] hover:bg-quaternary";

/**
 * A 32px action in the bar (8px corners, concentric with the bar's 12px
 * corners and 4px padding). Labelled actions collapse to an icon with a
 * tooltip when space is short.
 */
function ToolbarAction({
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
    active === true ? TOOLBAR_ACTIVE_BUTTON_CLASSES : TOOLBAR_IDLE_BUTTON_CLASSES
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

/**
 * Three groups, most used first: AI edits with labels (quick edit is the
 * bar's one accent), self-explaining icon tools (crop, download, send), and
 * the overflow menu always last.
 */
export const FloatingToolbar = memo(function FloatingToolbar({
  anchor,
  selectedCount,
  canCrop,
  canResetCrop = false,
  hideAiActions = false,
  canSendToChat = true,
  isBusy = false,
  quickEditRequestToken,
  onQuickEditClose,
  portalScopeId,
  outerRef,
  onBarWidthChange,
  onEditAction,
  onStartCrop,
  onResetCrop,
  onDuplicate,
  onDelete,
  onDownload,
  onSendToChat,
}: FloatingToolbarProps) {
  const messages = useCommaMessages();
  const [quickEditOpen, setQuickEditOpen] = useState(false);
  const [prompt, setPrompt] = useState("");
  const inputRef = useRef<HTMLInputElement | null>(null);
  const barRef = useRef<HTMLDivElement | null>(null);
  const onBarWidthChangeRef = useRef(onBarWidthChange);
  onBarWidthChangeRef.current = onBarWidthChange;
  const single = selectedCount === 1;
  const [measuredWidth, setMeasuredWidth] = useState<number>(
    single ? TOOLBAR_ESTIMATED_WIDTH : 120
  );
  const compact = anchor.viewportW < TOOLBAR_COMPACT_WIDTH;

  useEffect(() => {
    const el = barRef.current;
    if (!el) return;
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
        if (entry) {
          report(entry.borderBoxSize?.[0]?.inlineSize ?? entry.contentRect.width);
        }
      });
      ro.observe(el);
      return () => ro.disconnect();
    }
    report(single ? TOOLBAR_ESTIMATED_WIDTH : 120);
    return undefined;
  }, [single, canCrop, compact]);

  useEffect(() => {
    if (quickEditOpen) {
      inputRef.current?.focus();
    }
  }, [quickEditOpen]);

  // Close inline prompt when selection changes
  useEffect(() => {
    setQuickEditOpen(false);
  }, [selectedCount]);

  // Open inline prompt when triggered externally (e.g. canvas card context menu)
  useEffect(() => {
    if (quickEditRequestToken && quickEditRequestToken > 0) {
      setQuickEditOpen(true);
    }
  }, [quickEditRequestToken]);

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

  const handleQuickEditSubmit = (event: FormEvent) => {
    event.preventDefault();
    const trimmed = prompt.trim();
    if (!trimmed) return;
    onEditAction("quick_edit", trimmed);
    setPrompt("");
    closeQuickEdit(true);
  };

  const { left: clampedLeft, top: clampedTop } = computeFloatingToolbarPosition(
    anchor,
    measuredWidth
  );

  const showResetCrop = Boolean(single && canResetCrop && onResetCrop);
  const canvasItems = Boolean(onDuplicate || showResetCrop);
  const showSplitLayers = single && !hideAiActions;
  const hasOverflow = showSplitLayers || canvasItems || Boolean(onDelete);

  return (
    <div
      ref={outerRef}
      className="group pointer-events-auto absolute z-20 flex flex-col items-center"
      data-testid="whiteboard-floating-toolbar"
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
        className={`flex h-9 items-center gap-0.5 rounded-xl p-xs ${whiteboardFloatingSurfaceClasses} ${whiteboardRaisedShadowClasses}`}
        style={{ maxWidth: `${Math.max(180, anchor.viewportW - 24)}px` }}
        role="toolbar"
        aria-label={messages.whiteboard_toolbar_aria()}
      >
        {single ? (
          <>
            {!hideAiActions ? (
              <>
                <ToolbarAction
                  label={messages.whiteboard_quick_edit()}
                  icon={<BubblePlusIcon />}
                  showLabel
                  active={quickEditOpen}
                  isDisabled={isBusy}
                  testId="whiteboard-action-quick-edit"
                  onPress={() => setQuickEditOpen((v) => !v)}
                />
                <ToolbarAction
                  label={messages.whiteboard_remove_bg()}
                  icon={<RemoveBackgroundIcon />}
                  showLabel={!compact}
                  isDisabled={isBusy}
                  testId="whiteboard-action-remove-bg"
                  onPress={() => onEditAction("remove_bg")}
                />
                <ToolbarAction
                  label={messages.whiteboard_upscale()}
                  icon={<HdIcon />}
                  showLabel={!compact}
                  isDisabled={isBusy}
                  testId="whiteboard-action-upscale"
                  onPress={() => onEditAction("upscale")}
                />
                <ToolbarDivider />
              </>
            ) : null}
            {canCrop ? (
              <ToolbarAction
                label={messages.whiteboard_crop()}
                icon={<CropIcon />}
                showLabel={false}
                isDisabled={isBusy}
                testId="whiteboard-action-crop"
                onPress={onStartCrop}
              />
            ) : null}
          </>
        ) : null}

        <ToolbarAction
          label={messages.whiteboard_download()}
          icon={<DownloadIcon />}
          showLabel={false}
          isDisabled={isBusy}
          testId="whiteboard-action-download"
          onPress={onDownload}
        />
        {canSendToChat ? (
          <ToolbarAction
            label={messages.whiteboard_send_to_chat()}
            icon={<SendIcon />}
            showLabel={false}
            isDisabled={isBusy}
            testId="whiteboard-action-send-to-chat"
            onPress={onSendToChat}
          />
        ) : null}

        {hasOverflow ? (
          <>
            <ToolbarDivider />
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
                    TOOLBAR_IDLE_BUTTON_CLASSES,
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
                    if (key === "split-layers") onEditAction("split_layers");
                    else if (key === "duplicate") onDuplicate?.();
                    else if (key === "reset-crop") onResetCrop?.();
                    else if (key === "delete") onDelete?.();
                  }}
                >
                  {showSplitLayers ? (
                    <MenuItem
                      id="split-layers"
                      icon={<LayersTwoIcon />}
                      textValue={messages.whiteboard_split_layers()}
                    >
                      {messages.whiteboard_split_layers()}
                    </MenuItem>
                  ) : null}
                  {showSplitLayers && canvasItems ? <MenuSeparator /> : null}
                  {onDuplicate ? (
                    <MenuItem
                      id="duplicate"
                      icon={<CopyIcon />}
                      shortcut="⌘D"
                      textValue={messages.whiteboard_duplicate_node()}
                    >
                      {messages.whiteboard_duplicate_node()}
                    </MenuItem>
                  ) : null}
                  {showResetCrop ? (
                    <MenuItem
                      id="reset-crop"
                      icon={<ResetIcon />}
                      textValue={messages.whiteboard_reset_crop()}
                    >
                      {messages.whiteboard_reset_crop()}
                    </MenuItem>
                  ) : null}
                  {onDelete ? (
                    <>
                      {showSplitLayers || canvasItems ? <MenuSeparator /> : null}
                      <MenuItem
                        id="delete"
                        icon={<TrashCanIcon />}
                        tone="destructive"
                        shortcut="⌫"
                        textValue={messages.whiteboard_delete_node()}
                      >
                        {messages.whiteboard_delete_node()}
                      </MenuItem>
                    </>
                  ) : null}
                </Menu>
              </MenuPopover>
            </MenuTrigger>
          </>
        ) : null}
      </div>

      {quickEditOpen ? (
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
