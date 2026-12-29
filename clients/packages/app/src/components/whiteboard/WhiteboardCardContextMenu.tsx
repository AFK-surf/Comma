/**
 * Figma-aligned right-click context menu for Whiteboard canvas cards.
 *
 * Uses `@comma/ui`'s `MenuPopover` + `Menu` (Portal-rendered, viewport-clamped,
 * Escape / outside-click dismissal, design-system tokens).
 *
 * Grouping & permission convergence:
 * - Writable single image: AI ops | Crop / Reset crop / Send to Chat | Layer order | Copy / Download / Duplicate | Delete
 * - Writable single video: Send to Chat / Trim / Reset trim / Extract frame | Layer order | Download / Duplicate | Delete
 * - Writable multi-selection: Send to Chat | Layer order | Duplicate | Delete
 * - Read-only / Guest / Ended task: safe read-only items only (Copy + Download for image; Download for video/multi)
 * - Pending running card: Delete (when writable); Failed card: Retry (if valid source & writable) + Delete (when writable)
 */

import { useCommaMessages } from "@comma/i18n/react";
import {
  Menu,
  MenuItem,
  MenuPopover,
  MenuSeparator,
  menuCompactClasses,
  type MenuPointerOffsets,
} from "@comma/ui/components/menu";
import { detectAppKeybindingPlatform } from "@comma/ui/components/settings-shortcut";
import { Fragment, memo, useMemo, type RefObject } from "react";
import {
  isFullCrop,
  isVideoTrimmed,
  type WhiteboardNode,
  type WhiteboardReorderMode,
} from "./engine/schema";
import type { BoardCapabilities } from "./WhiteboardPanel";

export type WhiteboardCardContextMenuAction =
  | "quick_edit"
  | "remove_bg"
  | "upscale"
  | "split_layers"
  | "crop"
  | "reset_crop"
  | "trim"
  | "reset_trim"
  | "extract_frame"
  | "send_to_chat"
  | "bring_to_front"
  | "bring_forward"
  | "send_backward"
  | "send_to_back"
  | "copy"
  | "download"
  | "duplicate"
  | "retry"
  | "delete";

export interface WhiteboardCardContextMenuReorderState {
  front: boolean;
  forward: boolean;
  backward: boolean;
  back: boolean;
}

export interface WhiteboardCardContextMenuProps {
  portalScopeId?: string | undefined;
  triggerRef: RefObject<Element | null>;
  isOpen: boolean;
  onOpenChange: (open: boolean) => void;
  pointerOffsets: MenuPointerOffsets | null;
  selectedNodes: readonly WhiteboardNode[];
  capabilities: BoardCapabilities;
  canReorder: WhiteboardCardContextMenuReorderState;
  canRetryFailed?: boolean | undefined;
  isBusy?: boolean | undefined;
  onAction: (action: WhiteboardCardContextMenuAction) => void;
}

interface MenuEntry {
  id: WhiteboardCardContextMenuAction;
  label: string;
  shortcut?: string | undefined;
  disabled?: boolean | undefined;
  tone?: "default" | "destructive" | undefined;
}

export function reorderActionToMode(
  action: WhiteboardCardContextMenuAction
): WhiteboardReorderMode | null {
  switch (action) {
    case "bring_to_front":
      return "front";
    case "bring_forward":
      return "forward";
    case "send_backward":
      return "backward";
    case "send_to_back":
      return "back";
    default:
      return null;
  }
}

/* oxlint-disable jsx-a11y/no-autofocus -- Context menus receive keyboard focus when opened. */
export const WhiteboardCardContextMenu = memo(function WhiteboardCardContextMenu({
  triggerRef,
  isOpen,
  onOpenChange,
  pointerOffsets,
  selectedNodes,
  capabilities,
  canReorder,
  canRetryFailed = false,
  isBusy = false,
  onAction,
  portalScopeId,
}: WhiteboardCardContextMenuProps) {
  const messages = useCommaMessages();
  const isMac = detectAppKeybindingPlatform() === "macos";

  const groups = useMemo<MenuEntry[][]>(() => {
    if (selectedNodes.length === 0) return [];
    const single = selectedNodes.length === 1 ? selectedNodes[0]! : null;
    const modPrefix = isMac ? "⌘" : "Ctrl+";

    const layerGroup = (): MenuEntry[] => [
      {
        id: "bring_to_front",
        label: messages.whiteboard_bring_to_front(),
        shortcut: "]",
        disabled: !canReorder.front,
      },
      {
        id: "bring_forward",
        label: messages.whiteboard_bring_forward(),
        shortcut: `${modPrefix}]`,
        disabled: !canReorder.forward,
      },
      {
        id: "send_backward",
        label: messages.whiteboard_send_backward(),
        shortcut: `${modPrefix}[`,
        disabled: !canReorder.backward,
      },
      {
        id: "send_to_back",
        label: messages.whiteboard_send_to_back(),
        shortcut: "[",
        disabled: !canReorder.back,
      },
    ];

    // 1. Single pending / failed placeholder card
    if (single?.pending_task) {
      if (!capabilities.canWriteDoc) return [];
      const entries: MenuEntry[] = [];
      if (
        single.pending_task.status === "failed" &&
        capabilities.canRunAiOps &&
        canRetryFailed
      ) {
        entries.push({
          id: "retry",
          label: messages.whiteboard_retry(),
          disabled: isBusy,
        });
      }
      entries.push({
        id: "delete",
        label: messages.whiteboard_delete_node(),
        tone: "destructive",
      });
      return [entries];
    }

    // 2. Read-only / Guest / Ended collaboration task: strictly safe read-only items
    if (!capabilities.canWriteDoc) {
      if (single && single.kind === "image") {
        return [
          [
            { id: "copy", label: messages.common_copy(), disabled: isBusy },
            {
              id: "download",
              label: messages.whiteboard_download(),
              disabled: isBusy,
            },
          ],
        ];
      }
      const hasDownloadable = selectedNodes.some((n) => !n.pending_task);
      if (!hasDownloadable) return [];
      return [
        [
          {
            id: "download",
            label: messages.whiteboard_download(),
            disabled: isBusy,
          },
        ],
      ];
    }

    // 3. Writable single image
    if (single && single.kind === "image") {
      const result: MenuEntry[][] = [];
      if (capabilities.canRunAiOps) {
        result.push([
          {
            id: "quick_edit",
            label: messages.whiteboard_quick_edit(),
            disabled: isBusy,
          },
          {
            id: "remove_bg",
            label: messages.whiteboard_remove_bg(),
            disabled: isBusy,
          },
          {
            id: "upscale",
            label: messages.whiteboard_upscale(),
            disabled: isBusy,
          },
          {
            id: "split_layers",
            label: messages.whiteboard_split_layers(),
            disabled: isBusy,
          },
        ]);
      }

      const editGroup: MenuEntry[] = [
        { id: "crop", label: messages.whiteboard_crop(), disabled: isBusy },
      ];
      if (!isFullCrop(single.crop)) {
        editGroup.push({
          id: "reset_crop",
          label: messages.whiteboard_reset_crop(),
          disabled: isBusy,
        });
      }
      if (capabilities.canSendToChat) {
        editGroup.push({
          id: "send_to_chat",
          label: messages.whiteboard_send_to_chat(),
          disabled: isBusy,
        });
      }
      result.push(editGroup);
      result.push(layerGroup());
      result.push([
        { id: "copy", label: messages.common_copy(), disabled: isBusy },
        {
          id: "download",
          label: messages.whiteboard_download(),
          disabled: isBusy,
        },
        {
          id: "duplicate",
          label: messages.whiteboard_duplicate_node(),
          disabled: isBusy,
        },
      ]);
      result.push([
        {
          id: "delete",
          label: messages.whiteboard_delete_node(),
          tone: "destructive",
        },
      ]);
      return result;
    }

    // 4. Writable single video
    if (single && single.kind === "video") {
      const result: MenuEntry[][] = [];
      const videoGroup: MenuEntry[] = [];
      if (capabilities.canSendToChat) {
        videoGroup.push({
          id: "send_to_chat",
          label: messages.whiteboard_send_to_chat(),
          disabled: isBusy,
        });
      }
      if (capabilities.canExportVideo) {
        videoGroup.push({
          id: "trim",
          label: messages.whiteboard_video_trim(),
          disabled: isBusy,
        });
        if (isVideoTrimmed(single.video)) {
          videoGroup.push({
            id: "reset_trim",
            label: messages.whiteboard_video_reset_trim(),
            disabled: isBusy,
          });
        }
      }
      if (capabilities.canUploadMedia) {
        videoGroup.push({
          id: "extract_frame",
          label: messages.whiteboard_video_extract_frame(),
          disabled: isBusy,
        });
      }
      if (videoGroup.length > 0) result.push(videoGroup);
      result.push(layerGroup());
      result.push([
        {
          id: "download",
          label: messages.whiteboard_download(),
          disabled: isBusy,
        },
        {
          id: "duplicate",
          label: messages.whiteboard_duplicate_node(),
          disabled: isBusy,
        },
      ]);
      result.push([
        {
          id: "delete",
          label: messages.whiteboard_delete_node(),
          tone: "destructive",
        },
      ]);
      return result;
    }

    // 5. Writable multi-selection
    const result: MenuEntry[][] = [];
    if (capabilities.canSendToChat) {
      result.push([
        {
          id: "send_to_chat",
          label: messages.whiteboard_send_to_chat(),
          disabled: isBusy,
        },
      ]);
    }
    result.push(layerGroup());
    result.push([
      {
        id: "duplicate",
        label: messages.whiteboard_duplicate_node(),
        disabled: isBusy,
      },
    ]);
    result.push([
      {
        id: "delete",
        label: messages.whiteboard_delete_node(),
        tone: "destructive",
      },
    ]);
    return result;
  }, [
    canReorder,
    canRetryFailed,
    capabilities,
    isBusy,
    isMac,
    messages,
    selectedNodes,
  ]);

  if (groups.length === 0) return null;

  return (
    <MenuPopover
      data-whiteboard-portal={portalScopeId}
      crossOffset={pointerOffsets?.crossOffset ?? 0}
      isOpen={isOpen}
      offset={pointerOffsets?.offset ?? 0}
      onOpenChange={onOpenChange}
      placement="right top"
      triggerRef={triggerRef}
    >
      <Menu
        aria-label={messages.whiteboard_default_title()}
        autoFocus="first"
        className={menuCompactClasses}
        data-testid="whiteboard-card-context-menu"
        onAction={(key) => {
          onAction(String(key) as WhiteboardCardContextMenuAction);
        }}
        onClose={() => onOpenChange(false)}
      >
        {groups.map((group, groupIdx) => (
          <Fragment key={group.map((entry) => entry.id).join(",")}>
            {groupIdx > 0 ? <MenuSeparator /> : null}
            {group.map((entry) => (
              <MenuItem
                id={entry.id}
                key={entry.id}
                {...(entry.disabled ? { isDisabled: true } : {})}
                {...(entry.shortcut ? { shortcut: entry.shortcut } : {})}
                {...(entry.tone ? { tone: entry.tone } : {})}
              >
                {entry.label}
              </MenuItem>
            ))}
          </Fragment>
        ))}
      </Menu>
    </MenuPopover>
  );
});
