import { uiClock } from "@comma/ui/clock";
import {
  createContext,
  useCallback,
  useContext,
  useEffect,
  useMemo,
  useState,
  type ReactNode,
} from "react";
import type { ChatThreadScope } from "@comma/chat-contract";
import { useIsGuestSession } from "../auth-context";
import { useOptionalCommaClientSettings } from "../commaClientSettings";

/** The Router chat (`user_chat`) whose threads a surface shows. */
export type RouterThreadTarget = {
  conversationId: string;
  groupId: string;
  workspaceId: string;
};

/**
 * Why a thread opens. Browsing (a thread bar, a step, a link from elsewhere) leaves focus on the thread so M and K
 * step at once; replying (a message's Reply) puts it in the thread's composer.
 */
export type RouterThreadIntent = "browse" | "reply";

export type RouterThreadRequest = {
  intent: RouterThreadIntent;
  /** A message inside the thread to scroll to and mark, from a search result or a notification. */
  messageId?: string | undefined;
  rootMessageId: string;
  /** Counts opens: opening the open thread again moves focus as its intent asks. */
  seq: number;
};

export type RouterThreadOpenOptions = {
  intent?: RouterThreadIntent | undefined;
  messageId?: string | undefined;
};

export type RouterThreadHost = {
  /** Home shows a thread beside its Router chat; the floating Router hands it to Home. */
  kind: "home" | "floating";
  /** Thread replies stay out of the main chat (the reader's setting is off). */
  folded: boolean;
  close: () => void;
  open: (rootMessageId: string, options?: RouterThreadOpenOptions) => void;
  request: RouterThreadRequest | undefined;
  /** The thread shown: the open one, or the one just closed while its sidebar leaves. */
  shown: RouterThreadRequest | undefined;
  /** Where Home's thread sidebar mounts the open thread. */
  slot: HTMLElement | null;
  setSlot: (slot: HTMLElement | null) => void;
  target: RouterThreadTarget;
};

const RouterThreadHostContext = createContext<RouterThreadHost | undefined>(undefined);

export function useRouterThreadHost(): RouterThreadHost | undefined {
  return useContext(RouterThreadHostContext);
}

/**
 * Whether the Router chat has threads here: a Debug setting, off by default. Off, the Router chat is one flat chat as
 * before threads: every reply in it, no thread bars, sidebar, Inbox section or unread dot, and nothing asked of the
 * threads API. A guest never has them (the threads API refuses it).
 */
export function useRouterThreadsEnabled(): boolean {
  const enabled = useOptionalCommaClientSettings()?.routerThreadsEnabled === true;
  return !useIsGuestSession() && enabled;
}

/**
 * What the Router chat shows of its threads: their replies folded behind their roots (`main`, the default), or inline
 * (`all`) where the reader shows them in the chat, or where it has no threads (`useRouterThreadsEnabled`).
 */
export function useRouterThreadScope(): ChatThreadScope {
  const settings = useOptionalCommaClientSettings();
  const enabled = useRouterThreadsEnabled();
  return enabled && settings?.showThreadRepliesInMain !== true ? "main" : "all";
}

/** Whether the reader keeps Router thread replies folded behind their roots (the default). */
export function useRouterThreadsFolded(): boolean {
  return useRouterThreadScope() === "main";
}

/** How long a closed thread stays mounted while Home's sidebar folds or slides away. */
export const ROUTER_THREAD_EXIT_MS = 480;

export function routerThreadTargetKey(target: RouterThreadTarget | undefined) {
  return target
    ? `${target.workspaceId}/${target.groupId}/${target.conversationId}`
    : "";
}

/**
 * Home's thread state: which thread is open and how it opened. It belongs to one Router chat: another workspace's
 * chat starts with none open, so no thread, draft or unread mark crosses a workspace.
 */
export function HomeRouterThreadProvider({
  children,
  target,
}: {
  children: ReactNode;
  target: RouterThreadTarget | undefined;
}) {
  const enabled = useRouterThreadsEnabled();
  const folded = useRouterThreadsFolded();
  const targetKey = routerThreadTargetKey(target);
  const [state, setState] = useState<{
    key: string;
    leaving: RouterThreadRequest | undefined;
    request: RouterThreadRequest | undefined;
  }>({ key: targetKey, leaving: undefined, request: undefined });
  // Another Router chat (a workspace switch): the open thread was the last chat's, so it goes at once. Threads turned
  // off close it at once too: turned on again, none is open.
  if (
    state.key !== targetKey ||
    (!enabled && (state.request !== undefined || state.leaving !== undefined))
  )
    setState({ key: targetKey, leaving: undefined, request: undefined });
  const current = state.key === targetKey ? state : undefined;
  const request = current?.request;
  const leaving = current?.leaving;
  // A closed thread stays on screen only while its sidebar leaves.
  useEffect(() => {
    if (!leaving) return undefined;
    return uiClock.after(ROUTER_THREAD_EXIT_MS, () =>
      setState((now) =>
        now.leaving === leaving ? { ...now, leaving: undefined } : now
      )
    );
  }, [leaving]);
  const [slot, setSlot] = useState<HTMLElement | null>(null);
  const open = useCallback(
    (rootMessageId: string, options?: RouterThreadOpenOptions) => {
      setState((previous) => ({
        key: targetKey,
        leaving: undefined,
        request: {
          intent: options?.intent ?? "browse",
          ...(options?.messageId ? { messageId: options.messageId } : {}),
          rootMessageId,
          seq: (previous.request?.seq ?? previous.leaving?.seq ?? 0) + 1,
        },
      }));
    },
    [targetKey]
  );
  const close = useCallback(() => {
    setState((previous) =>
      previous.request === undefined
        ? previous
        : { key: previous.key, leaving: previous.request, request: undefined }
    );
  }, []);
  // Without threads there is no host: the chat is the flat one, and nothing opens a thread.
  const value = useMemo<RouterThreadHost | undefined>(
    () =>
      target && enabled
        ? {
            close,
            folded,
            kind: "home",
            open,
            request,
            setSlot,
            shown: request ?? leaving,
            slot,
            target,
          }
        : undefined,
    // `targetKey` stands for `target`.
    // eslint-disable-next-line react-hooks/exhaustive-deps
    [close, enabled, folded, leaving, open, request, slot, targetKey]
  );
  return (
    <RouterThreadHostContext.Provider value={value}>
      {children}
    </RouterThreadHostContext.Provider>
  );
}

/** The floating Router's threads open in Home: `onOpen` takes the reader there. */
export function FloatingRouterThreadProvider({
  children,
  onOpen,
  target,
}: {
  children: ReactNode;
  onOpen: (
    target: RouterThreadTarget,
    rootMessageId: string,
    options?: RouterThreadOpenOptions
  ) => void;
  target: RouterThreadTarget | undefined;
}) {
  const enabled = useRouterThreadsEnabled();
  const folded = useRouterThreadsFolded();
  const targetKey = routerThreadTargetKey(target);
  const value = useMemo<RouterThreadHost | undefined>(
    () =>
      target && enabled
        ? {
            close: () => undefined,
            folded,
            kind: "floating",
            open: (rootMessageId, options) => onOpen(target, rootMessageId, options),
            request: undefined,
            setSlot: () => undefined,
            shown: undefined,
            slot: null,
            target,
          }
        : undefined,
    // `targetKey` stands for `target`.
    // eslint-disable-next-line react-hooks/exhaustive-deps
    [enabled, folded, onOpen, targetKey]
  );
  return (
    <RouterThreadHostContext.Provider value={value}>
      {children}
    </RouterThreadHostContext.Provider>
  );
}
