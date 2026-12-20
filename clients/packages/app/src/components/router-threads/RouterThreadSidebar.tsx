import { forwardRef, useCallback, useState, type CSSProperties } from "react";
import { createPortal } from "react-dom";
import type { MessageRow } from "../chat/thread/rows/MessageRow";
import { HomeThreadResizeHandle } from "./HomeThreadResizeHandle";
import { useRouterThreadHost } from "./routerThreadHost";
import { RouterThreadPane } from "./RouterThreadPane";
import { useRouterThreadActions, useRouterThreadList } from "./useRouterThreads";

/**
 * Whether Home's thread mounts in the drawer (else in the rail). A closing thread leaves from where it showed:
 * the drawer keeps it while it slides out even when the closed thread unfolds the rail behind it, and the rail
 * keeps it even when the closed rail folds.
 */
export function useHomeThreadInDrawer(open: boolean, railFolded: boolean): boolean {
  const [inDrawer, setInDrawer] = useState(railFolded);
  if (open && inDrawer !== railFolded) setInDrawer(railFolded);
  return open ? railFolded : inDrawer;
}

/**
 * Where Home's open thread slides in over the Router chat when the route cannot hold it beside the chat's floor
 * (a narrow window, or the Chat Sidebar taking the width). It moves on the compositor only, leaves faster than it
 * comes, and stops taking clicks the frame it starts to leave.
 */
export const HomeThreadDrawer = forwardRef<
  HTMLDivElement,
  {
    label: string;
    open: boolean;
    /** The reader's thread width; the drawer leaves 32px of the chat showing beside it. */
    width?: number | undefined;
    /** Lets the reader resize the open drawer from its leading edge. */
    onWidthChange?: ((width: number) => void) | undefined;
  }
>(function HomeThreadDrawer({ label, onWidthChange, open, width }, ref) {
  return (
    <aside
      aria-hidden={open ? undefined : true}
      aria-label={label}
      className="comma-home-thread-drawer"
      data-open={open ? "true" : "false"}
      data-testid="home-thread-drawer"
      inert={open ? undefined : true}
      ref={ref}
      style={
        width === undefined
          ? undefined
          : ({ "--comma-home-thread-drawer-width": `${width}px` } as CSSProperties)
      }
    >
      {/* Only while open: a leaving drawer offers no edge to grab. */}
      {open && width !== undefined && onWidthChange ? (
        <HomeThreadResizeHandle
          edge="inside"
          onWidthChange={onWidthChange}
          width={width}
        />
      ) : null}
    </aside>
  );
});

/**
 * Home's thread sidebar: the open Router thread, rendered from inside the Router chat (so its cards, links and
 * forwarding work as in the chat) into the rail or drawer Home lays out for it. M and K step through the threads in
 * the Inbox's order, newest reply first.
 */
export function HomeRouterThreadSidebar({
  onRevealRoot,
  rowProps,
  surfaceActive,
}: {
  /** Shows the thread's root in the chat when the reader steps to another thread. */
  onRevealRoot: (rootMessageId: string) => void;
  rowProps?: Pick<
    Parameters<typeof MessageRow>[0],
    "onOpenConversationRef" | "onPreviewLocalFile"
  >;
  surfaceActive: boolean;
}) {
  const host = useRouterThreadHost();
  const target = host?.kind === "home" ? host.target : undefined;
  const actions = useRouterThreadActions(target);
  const { items } = useRouterThreadList(target);
  const open = host?.open;
  const step = useCallback(
    (rootMessageId: string) => {
      open?.(rootMessageId, { intent: "browse" });
      onRevealRoot(rootMessageId);
    },
    [onRevealRoot, open]
  );
  const shown = host?.shown;
  if (!host || !target || !shown || !host.slot) return null;
  const isOpen = host.request !== undefined;
  return createPortal(
    <RouterThreadPane
      actions={actions}
      focusRequest={isOpen ? shown : undefined}
      key={`${shown.rootMessageId}`}
      keyboardActive={surfaceActive && isOpen}
      onClose={host.close}
      onStep={step}
      order={items}
      rootMessageId={shown.rootMessageId}
      {...(rowProps ? { rowProps } : {})}
      target={target}
    />,
    host.slot
  );
}
