import { useEffect, useRef, useState, type ReactNode, type RefObject } from "react";
import { Button, MenuTrigger } from "react-aria-components";
import { useCommaMessages } from "@comma/i18n/react";
import { Dialog } from "../dialog";
import { suspendHoverCards } from "../hover-card/HoverCard";
import {
  ArchiveIcon,
  ArrowUpRightIcon,
  CircleXIcon,
  MoreHorizontalIcon,
} from "../icons";
import { Menu, MenuItem, MenuPopover } from "../menu";
import { cx } from "../utils";

export interface TaskArchiveAction {
  disabledReason?: string | undefined;
  run: () => Promise<void>;
}

export interface TaskCloseAction {
  run: () => Promise<void>;
}

export interface TaskOpenExternalAction {
  label?: string | undefined;
  run: () => void;
}

type TaskArchiveMenuChildren = ReactNode | ((trigger: ReactNode) => ReactNode);

/**
 * 20px hover surface: 2px padding around the 16px glyph, transparent at rest,
 * `sidebar-bg-item` under the pointer. Its ring and reveal follow React Aria's
 * keyboard modality (`data-focus-visible`): the menu hands focus back to the
 * button after a pointer pick, which Chromium still counts as :focus-visible.
 */
const taskMoreButtonClassName =
  "inline-flex size-5 shrink-0 cursor-pointer items-center justify-center rounded-sm border-0 bg-transparent p-xxs text-sidebar-icon-primary outline-none transition-colors duration-[50ms] hover:bg-sidebar-bg-item hover:text-sidebar-icon-primary data-[focus-visible]:shadow-focus-gray aria-expanded:bg-sidebar-bg-item aria-expanded:text-sidebar-icon-primary [&_svg]:size-3.5";

const taskMoreButtonOverlayRevealClassName =
  "opacity-0 group-hover/task-actions:opacity-100 data-[focus-visible]:opacity-100 aria-expanded:opacity-100";

const taskMoreButtonSidebarRevealClassName =
  "pointer-events-none opacity-0 hover:bg-quaternary-hover aria-expanded:bg-quaternary-hover group-hover/task-actions:pointer-events-auto group-hover/task-actions:opacity-100 focus-visible:pointer-events-auto focus-visible:opacity-100 aria-expanded:pointer-events-auto aria-expanded:opacity-100";

const taskMoreButtonClusterClassName = "[&_svg]:size-3";
const taskMoreIconClusterClassName = "size-3";
const taskMoreIconOverlayClassName = "size-4";

/**
 * Wraps a Task's navigation control and supplies Archive. Callers that pass
 * element children keep the More button as a trailing overlay sibling. Callers
 * that pass a function receive that same trigger so it can sit with other
 * hover actions instead of covering them. The wrapper stays mounted when
 * Archive comes and goes so the wrapped row does not remount.
 *
 * `overlay="task-card"` places the button on a wrapped TaskCard's title line
 * and makes the title leave it room (task-board.css); `overlay="task-list-item"`
 * centres it vertically at a wrapped TaskListItem's end and reserves a quiet
 * slot in the row's trailing padding so revealing it on hover never covers the
 * trailing date or shifts the row; `overlay="sidebar-item"` aligns the button
 * over the trailing edge of a compact sidebar TaskListItem without reserving
 * width, revealing it on hover/focus while the row's timestamp fades out; the
 * default keeps it in the corner.
 */
export function TaskArchiveMenu({
  action: taskAction,
  children,
  closeAction,
  inline = false,
  openExternalAction,
  overlay = "corner",
}: {
  action?: TaskArchiveAction | undefined;
  children: TaskArchiveMenuChildren;
  closeAction?: TaskCloseAction | undefined;
  inline?: boolean;
  openExternalAction?: TaskOpenExternalAction | undefined;
  overlay?: "corner" | "task-card" | "task-list-item" | "sidebar-item" | "context-menu";
}) {
  const messages = useCommaMessages();
  const action = taskAction?.disabledReason ? undefined : taskAction;
  const hasMenu = Boolean(action || closeAction || openExternalAction);
  const Wrapper = inline ? "span" : "div";
  const wrapperRef = useRef<HTMLDivElement & HTMLSpanElement>(null);
  const [open, setOpen] = useState(false);
  const [confirmingClose, setConfirmingClose] = useState(false);
  const [pending, setPending] = useState(false);
  const placeTrigger = typeof children === "function";
  const contextMenuOnly = overlay === "context-menu" && !placeTrigger;
  const renderContent = (trigger: ReactNode) =>
    typeof children === "function" ? children(trigger) : children;

  useEffect(() => {
    if (!hasMenu) setOpen(false);
  }, [hasMenu]);

  useEffect(() => {
    if (!closeAction) setConfirmingClose(false);
  }, [closeAction]);

  useEffect(() => {
    if (open) return suspendHoverCards();
  }, [open]);

  const handleArchive = () => {
    if (!action) return;
    setPending(true);
    void action
      .run()
      .catch(() => undefined)
      .finally(() => setPending(false));
  };

  const handleClose = () => {
    if (!closeAction) return;
    setConfirmingClose(false);
    setPending(true);
    void closeAction
      .run()
      .catch(() => undefined)
      .finally(() => setPending(false));
  };

  const trigger =
    hasMenu && !contextMenuOnly ? (
      <ArchiveMenuTrigger
        canArchive={Boolean(action)}
        canClose={Boolean(closeAction)}
        className={
          placeTrigger
            ? taskMoreButtonClusterClassName
            : overlay === "sidebar-item"
              ? taskMoreButtonSidebarRevealClassName
              : taskMoreButtonOverlayRevealClassName
        }
        iconClassName={
          placeTrigger ? taskMoreIconClusterClassName : taskMoreIconOverlayClassName
        }
        onArchive={handleArchive}
        onRequestClose={() => setConfirmingClose(true)}
        openExternalAction={openExternalAction}
        open={open}
        pending={pending}
        setOpen={setOpen}
      />
    ) : null;
  const content = renderContent(placeTrigger ? trigger : null);

  return (
    <Wrapper
      ref={wrapperRef}
      data-slot={inline ? "task-archive-menu" : undefined}
      data-task-card-action={
        overlay === "task-card" && hasMenu && !placeTrigger ? "" : undefined
      }
      data-task-list-action={
        overlay === "task-list-item" && !placeTrigger ? "" : undefined
      }
      data-task-sidebar-action={
        overlay === "sidebar-item" && hasMenu && !placeTrigger ? "" : undefined
      }
      data-menu-open={open ? "true" : undefined}
      className={`group/task-actions relative min-w-0${inline ? " inline-block" : ""}`}
      onContextMenu={(event) => {
        if (hasMenu) {
          event.preventDefault();
          setOpen(true);
        }
      }}
    >
      {content}
      {contextMenuOnly && hasMenu && open ? (
        <ArchiveContextMenuPopover
          canArchive={Boolean(action)}
          canClose={Boolean(closeAction)}
          onArchive={handleArchive}
          onRequestClose={() => setConfirmingClose(true)}
          openExternalAction={openExternalAction}
          pending={pending}
          setOpen={setOpen}
          triggerRef={wrapperRef}
        />
      ) : null}
      {placeTrigger || contextMenuOnly || !hasMenu ? null : (
        <span
          className={
            overlay === "task-card"
              ? "comma-task-card-action"
              : overlay === "task-list-item"
                ? "comma-task-list-action"
                : overlay === "sidebar-item"
                  ? "comma-task-sidebar-action"
                  : "absolute right-0.5 top-0.5"
          }
        >
          {trigger}
        </span>
      )}
      {confirmingClose && closeAction ? (
        <Wrapper
          onContextMenu={(event) => event.stopPropagation()}
          onPointerDown={(event) => event.stopPropagation()}
        >
          <Dialog
            actions={[
              {
                hierarchy: "secondary-gray",
                label: messages.people_cancel(),
                onPress: () => setConfirmingClose(false),
              },
              {
                hierarchy: "destructive",
                label: messages.people_collab_close_confirm(),
                onPress: handleClose,
              },
            ]}
            description={messages.people_collab_close_description()}
            isOpen
            onOpenChange={(nextOpen) => {
              if (!nextOpen) setConfirmingClose(false);
            }}
            title={messages.people_collab_close_title()}
          />
        </Wrapper>
      ) : null}
    </Wrapper>
  );
}

function ArchiveMenuTrigger({
  canArchive,
  canClose,
  className,
  iconClassName,
  onArchive,
  onRequestClose,
  open,
  openExternalAction,
  pending,
  setOpen,
}: {
  canArchive: boolean;
  canClose: boolean;
  className?: string | undefined;
  iconClassName: string;
  onArchive: () => void;
  onRequestClose: () => void;
  open: boolean;
  openExternalAction?: TaskOpenExternalAction | undefined;
  pending: boolean;
  setOpen: (open: boolean) => void;
}) {
  const messages = useCommaMessages();
  // Lists render a trigger per Task; the menu mounts with its first opening
  // and stays mounted so it can animate out.
  const [opened, setOpened] = useState(open);
  if (open && !opened) setOpened(true);

  const openExternalLabel =
    openExternalAction?.label ?? messages.tasks_open_in_browser();
  const triggerLabel = canArchive
    ? messages.tasks_archive()
    : canClose
      ? messages.people_collab_close()
      : openExternalLabel;

  return (
    <MenuTrigger isOpen={open} onOpenChange={setOpen}>
      <Button
        aria-label={triggerLabel}
        className={cx(taskMoreButtonClassName, className)}
        onClick={(event) => event.stopPropagation()}
        onPointerDown={(event) => event.stopPropagation()}
      >
        <MoreHorizontalIcon className={iconClassName} />
      </Button>
      {opened ? (
        <MenuPopover placement="bottom end">
          <Menu
            aria-label={triggerLabel}
            onAction={(key) => {
              if (key === "open-external") {
                openExternalAction?.run();
              } else if (key === "archive") {
                onArchive();
              } else if (key === "close") {
                onRequestClose();
              }
            }}
          >
            {openExternalAction ? (
              <MenuItem
                id="open-external"
                icon={<ArrowUpRightIcon />}
                textValue={openExternalLabel}
              >
                {openExternalLabel}
              </MenuItem>
            ) : null}
            {canArchive ? (
              <MenuItem
                id="archive"
                icon={<ArchiveIcon />}
                isDisabled={pending}
                textValue={messages.tasks_archive()}
              >
                {messages.tasks_archive()}
              </MenuItem>
            ) : null}
            {canClose ? (
              <MenuItem
                id="close"
                icon={<CircleXIcon />}
                isDisabled={pending}
                textValue={messages.people_collab_close()}
                tone="destructive"
              >
                {messages.people_collab_close()}
              </MenuItem>
            ) : null}
          </Menu>
        </MenuPopover>
      ) : null}
    </MenuTrigger>
  );
}

function ArchiveContextMenuPopover({
  canArchive,
  canClose,
  onArchive,
  onRequestClose,
  openExternalAction,
  pending,
  setOpen,
  triggerRef,
}: {
  canArchive: boolean;
  canClose: boolean;
  onArchive: () => void;
  onRequestClose: () => void;
  openExternalAction?: TaskOpenExternalAction | undefined;
  pending: boolean;
  setOpen: (open: boolean) => void;
  triggerRef: RefObject<Element | null>;
}) {
  const messages = useCommaMessages();
  const openExternalLabel =
    openExternalAction?.label ?? messages.tasks_open_in_browser();
  const triggerLabel = canArchive
    ? messages.tasks_archive()
    : canClose
      ? messages.people_collab_close()
      : openExternalLabel;

  return (
    <MenuPopover
      isOpen
      onOpenChange={setOpen}
      placement="bottom end"
      triggerRef={triggerRef}
    >
      <Menu
        aria-label={triggerLabel}
        onAction={(key) => {
          setOpen(false);
          if (key === "open-external") {
            openExternalAction?.run();
          } else if (key === "archive") {
            onArchive();
          } else if (key === "close") {
            onRequestClose();
          }
        }}
      >
        {openExternalAction ? (
          <MenuItem
            id="open-external"
            icon={<ArrowUpRightIcon />}
            textValue={openExternalLabel}
          >
            {openExternalLabel}
          </MenuItem>
        ) : null}
        {canArchive ? (
          <MenuItem
            id="archive"
            icon={<ArchiveIcon />}
            isDisabled={pending}
            textValue={messages.tasks_archive()}
          >
            {messages.tasks_archive()}
          </MenuItem>
        ) : null}
        {canClose ? (
          <MenuItem
            id="close"
            icon={<CircleXIcon />}
            isDisabled={pending}
            textValue={messages.people_collab_close()}
            tone="destructive"
          >
            {messages.people_collab_close()}
          </MenuItem>
        ) : null}
      </Menu>
    </MenuPopover>
  );
}
