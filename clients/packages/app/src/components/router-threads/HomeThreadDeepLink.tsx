import { useNavigate, useRouter, useRouterState } from "@tanstack/react-router";
import { useEffect } from "react";
import { useRouterThreadHost, useRouterThreadsEnabled } from "./routerThreadHost";

/** Builds Home's link to a Router thread: `/?thread=<root>&workspace=<id>`, with `message` for one inside it. */
export function routerThreadHomeSearch({
  focus,
  messageId,
  rootMessageId,
  workspaceId,
}: {
  /** `reply`: the thread's composer takes the keyboard, as a message's Reply does. */
  focus?: "reply" | undefined;
  messageId?: string | undefined;
  rootMessageId: string;
  workspaceId: string;
}) {
  return {
    thread: rootMessageId,
    workspace: workspaceId,
    ...(messageId && messageId !== rootMessageId ? { message: messageId } : {}),
    ...(focus ? { focus } : {}),
  };
}

/**
 * Opens the thread a link to Home names (the floating Router, search, a notification) once Home shows that
 * workspace's Router chat, then drops it from the address: going back does not open it again.
 */
export function HomeThreadDeepLink({ active }: { active: boolean }) {
  // An isolated render (a story, a test) has no router and no address to read.
  const router = useRouter({ warn: false });
  return router ? <OpenLinkedThread active={active} /> : null;
}

function OpenLinkedThread({ active }: { active: boolean }) {
  const host = useRouterThreadHost();
  const enabled = useRouterThreadsEnabled();
  const navigate = useNavigate();
  const link = useRouterState({
    select: (state) => {
      const search = state.location.search as {
        focus?: unknown;
        message?: unknown;
        thread?: unknown;
        workspace?: unknown;
      };
      return typeof search.thread === "string" && search.thread
        ? {
            focus: search.focus === "reply" ? ("reply" as const) : undefined,
            message: typeof search.message === "string" ? search.message : undefined,
            thread: search.thread,
            workspace:
              typeof search.workspace === "string" ? search.workspace : undefined,
          }
        : undefined;
    },
    structuralSharing: true,
  });
  const thread = link?.thread;
  const message = link?.message;
  const focus = link?.focus;
  const workspace = link?.workspace;
  const hostWorkspace = host?.target.workspaceId;
  const open = host?.open;
  useEffect(() => {
    if (!active || !thread) return;
    // Without Router threads the link opens nothing: Home drops it and shows its chat.
    if (enabled) {
      if (!open || !hostWorkspace) return;
      // Another workspace's thread waits until Home shows that workspace's chat.
      if (workspace && workspace !== hostWorkspace) return;
      open(thread, {
        intent: focus === "reply" ? "reply" : "browse",
        ...(message ? { messageId: message } : {}),
      });
    }
    void navigate({
      replace: true,
      search: (search) => ({
        ...search,
        focus: undefined,
        message: undefined,
        thread: undefined,
      }),
      to: "/",
    });
  }, [
    active,
    enabled,
    focus,
    hostWorkspace,
    message,
    navigate,
    open,
    thread,
    workspace,
  ]);
  return null;
}
