import type { ChatDraftEntry } from "@comma/chat-contract";
import type { ChatConversationRef } from "@comma/core/chat";
import {
  createContext,
  useCallback,
  useContext,
  useEffect,
  useMemo,
  useRef,
  useState,
  type ReactNode,
} from "react";
import { useOnboardingHandoff } from "../onboarding/onboardingHandoff";
import type { RecommendationComposerPrompt } from "../recommendations/briefingShared";

export interface RouterChatTarget {
  conversationId: string;
  groupId: string;
  workspaceId: string;
}

export interface RouterChatOpenOptions {
  expanded?: boolean | undefined;
  focus?: boolean | undefined;
}

export interface RouterChatFloatingBridge {
  conversationTarget: RouterChatTarget | undefined;
  openConversationRef: (ref: ChatConversationRef) => void;
  openInCommaBrowser: (
    url: string,
    options?: { sourceId?: string | undefined }
  ) => void;
  sendPrompt: (text: string) => void;
  setDraftText: (text: string, entry?: ChatDraftEntry) => void;
  stagePrompt: (prompt: RecommendationComposerPrompt) => void;
  stagedPromptTexts: ReadonlySet<string>;
  workspaceId: string | undefined;
}

export interface RouterChatFloatingContextValue {
  /** Whether the persistent floating Router host is active in this session. */
  enabled: boolean;
  /** Whether the floating Router mini-window is currently open. */
  isOpen: boolean;
  /** Whether the floating Router mini-window is expanded to its larger size. */
  isExpanded: boolean;
  /**
   * Whether the live Router chat session has been activated at least once.
   * Stays false until the user opens the launcher or triggers a Router action,
   * avoiding unnecessary background subscriptions on cold loads of other routes.
   */
  sessionMounted: boolean;
  /** Monotonic counter bumped whenever callers ask to focus the Router composer. */
  focusRequest: number;
  open: (options?: RouterChatOpenOptions) => void;
  close: () => void;
  toggle: () => void;
  toggleExpanded: () => void;
  sendPrompt: (text: string) => void;
  stagePrompt: (prompt: RecommendationComposerPrompt) => void;
  setDraftText: (text: string, entry?: ChatDraftEntry) => void;
  stagedPromptTexts: ReadonlySet<string>;
  openInCommaBrowser: (
    url: string,
    options?: { sourceId?: string | undefined }
  ) => void;
  openConversationRef: (ref: ChatConversationRef) => void;
  conversationTarget: RouterChatTarget | undefined;
  workspaceId: string | undefined;
  /** Internal registration called by FloatingRouterChatSession. */
  registerBridge: (bridge: RouterChatFloatingBridge | null) => void;
}

/**
 * Stable Router actions. The value never changes after mount (only with
 * `enabled`), so action-only callers do not render again when the Router opens,
 * expands, gets a focus request or binds a new conversation.
 */
export interface RouterChatFloatingActions {
  enabled: boolean;
  open: (options?: RouterChatOpenOptions) => void;
  close: () => void;
  toggle: () => void;
  toggleExpanded: () => void;
  sendPrompt: (text: string) => void;
  stagePrompt: (prompt: RecommendationComposerPrompt) => void;
  setDraftText: (text: string, entry?: ChatDraftEntry) => void;
  openInCommaBrowser: (
    url: string,
    options?: { sourceId?: string | undefined }
  ) => void;
  openConversationRef: (ref: ChatConversationRef) => void;
  registerBridge: (bridge: RouterChatFloatingBridge | null) => void;
}

/** Window state. Only the floating host reads it. */
export interface RouterChatFloatingState {
  isOpen: boolean;
  isExpanded: boolean;
  sessionMounted: boolean;
  focusRequest: number;
}

/** What the bound Router conversation exposes to Home's Decision Desk. */
export interface RouterChatFloatingBridgeMeta {
  conversationTarget: RouterChatTarget | undefined;
  stagedPromptTexts: ReadonlySet<string>;
  workspaceId: string | undefined;
}

type PendingRouterAction =
  | { kind: "sendPrompt"; text: string }
  | { kind: "stagePrompt"; prompt: RecommendationComposerPrompt }
  | { kind: "setDraftText"; text: string; entry?: ChatDraftEntry | undefined }
  | {
      kind: "openInCommaBrowser";
      url: string;
      options?: { sourceId?: string | undefined } | undefined;
    }
  | { kind: "openConversationRef"; ref: ChatConversationRef };

const EMPTY_SET: ReadonlySet<string> = new Set();
const EMPTY_BRIDGE_META: RouterChatFloatingBridgeMeta = {
  conversationTarget: undefined,
  stagedPromptTexts: EMPTY_SET,
  workspaceId: undefined,
};
/**
 * Every app launch or page reload begins with the floating Router collapsed so
 * startup does not mount Home and the full Router conversation at once.
 * `expanded` is a lasting size preference and stays in localStorage.
 */
const ROUTER_FLOATING_STORAGE_KEY = "comma.router.floating.v1";

function readStoredExpanded(enabled: boolean): boolean {
  if (!enabled) return false;
  try {
    const raw = globalThis.localStorage?.getItem(ROUTER_FLOATING_STORAGE_KEY);
    if (!raw) return false;
    const parsed: unknown = JSON.parse(raw);
    return (
      Boolean(parsed) &&
      typeof parsed === "object" &&
      (parsed as { expanded?: unknown }).expanded === true
    );
  } catch {
    return false;
  }
}

function writeStoredExpanded(expanded: boolean) {
  try {
    globalThis.localStorage?.setItem(
      ROUTER_FLOATING_STORAGE_KEY,
      JSON.stringify({ expanded })
    );
  } catch {
    // Best-effort; in-memory state stays authoritative.
  }
}

function sameTarget(a: RouterChatTarget | undefined, b: RouterChatTarget | undefined) {
  if (a === b) return true;
  if (!a || !b) return false;
  return (
    a.conversationId === b.conversationId &&
    a.groupId === b.groupId &&
    a.workspaceId === b.workspaceId
  );
}

function sameTexts(a: ReadonlySet<string>, b: ReadonlySet<string>) {
  if (a === b) return true;
  if (a.size !== b.size) return false;
  for (const text of a) if (!b.has(text)) return false;
  return true;
}

const RouterChatFloatingActionsContext =
  createContext<RouterChatFloatingActions | null>(null);
const RouterChatFloatingStateContext = createContext<RouterChatFloatingState | null>(
  null
);
const RouterChatFloatingBridgeMetaContext =
  createContext<RouterChatFloatingBridgeMeta>(EMPTY_BRIDGE_META);
const RouterChatHomeFocusContext = createContext<number>(0);

export function RouterChatFloatingProvider({
  children,
  enabled = true,
  onHome = false,
}: {
  children: ReactNode;
  enabled?: boolean;
  /** True while Home is active and embeds Router Chat directly (no floating launcher). */
  onHome?: boolean;
}) {
  const [isOpen, setIsOpenState] = useState(false);
  const [isExpanded, setIsExpandedState] = useState(() => readStoredExpanded(enabled));
  const [sessionMounted, setSessionMounted] = useState(false);
  const [focusRequest, setFocusRequest] = useState(0);
  const [homeFocusRequest, setHomeFocusRequest] = useState(0);
  const [bridgeMeta, setBridgeMeta] =
    useState<RouterChatFloatingBridgeMeta>(EMPTY_BRIDGE_META);
  const isOpenRef = useRef(isOpen);
  isOpenRef.current = isOpen;
  const enabledRef = useRef(enabled);
  enabledRef.current = enabled;
  const onHomeRef = useRef(onHome);
  onHomeRef.current = onHome;
  const bridgeRef = useRef<RouterChatFloatingBridge | null>(null);
  const pendingActionsRef = useRef<PendingRouterAction[]>([]);

  const setIsOpen = useCallback((next: boolean | ((current: boolean) => boolean)) => {
    setIsOpenState((current) => {
      const resolved = typeof next === "function" ? next(current) : next;
      isOpenRef.current = resolved;
      return resolved;
    });
  }, []);

  // Entering Home hands Router Chat back to Home's embedded center column, so
  // any open floating window closes and resets its lazy session mount until
  // reopened on another route.
  useEffect(() => {
    if (onHome) {
      if (isOpenRef.current) setIsOpen(false);
      setSessionMounted(false);
    }
  }, [onHome, setIsOpen]);

  const drainPendingActions = useCallback((bridge: RouterChatFloatingBridge) => {
    const queued = pendingActionsRef.current;
    if (queued.length === 0) return;
    const remaining: PendingRouterAction[] = [];
    for (const action of queued) {
      if (action.kind === "sendPrompt") {
        bridge.sendPrompt(action.text);
      } else if (action.kind === "stagePrompt") {
        bridge.stagePrompt(action.prompt);
      } else if (action.kind === "setDraftText") {
        bridge.setDraftText(action.text, action.entry);
      } else if (action.kind === "openInCommaBrowser") {
        if (bridge.conversationTarget) {
          bridge.openInCommaBrowser(action.url, action.options);
        } else {
          remaining.push(action);
        }
      } else if (action.kind === "openConversationRef") {
        if (bridge.conversationTarget) {
          bridge.openConversationRef(action.ref);
        } else {
          remaining.push(action);
        }
      }
    }
    pendingActionsRef.current = remaining;
  }, []);

  // Callbacks stay in the ref; only the three data fields reach React state,
  // and only when one of them actually changed.
  const registerBridge = useCallback(
    (bridge: RouterChatFloatingBridge | null) => {
      bridgeRef.current = bridge;
      setBridgeMeta((current) => {
        const conversationTarget = bridge?.conversationTarget;
        const stagedPromptTexts = bridge?.stagedPromptTexts ?? EMPTY_SET;
        const workspaceId = bridge?.workspaceId;
        if (
          sameTarget(current.conversationTarget, conversationTarget) &&
          sameTexts(current.stagedPromptTexts, stagedPromptTexts) &&
          current.workspaceId === workspaceId
        ) {
          return current;
        }
        return !bridge
          ? EMPTY_BRIDGE_META
          : { conversationTarget, stagedPromptTexts, workspaceId };
      });
      if (bridge) drainPendingActions(bridge);
    },
    [drainPendingActions]
  );

  const open = useCallback(
    (options?: RouterChatOpenOptions) => {
      if (onHomeRef.current) {
        if (options?.focus !== false) {
          setHomeFocusRequest((count) => count + 1);
        }
        return;
      }
      setSessionMounted(true);
      setIsOpen(true);
      if (options?.expanded === true) {
        setIsExpandedState(true);
      }
      if (options?.focus !== false) {
        setFocusRequest((count) => count + 1);
      }
    },
    [setIsOpen]
  );

  // "Start chatting" at the end of first-launch onboarding hands focus to the
  // Router chat; Home handles its own embedded composer when active, while
  // other routes open the floating Router window.
  useOnboardingHandoff(() => {
    if (enabled && !onHomeRef.current) open({ focus: true });
  });

  const close = useCallback(() => {
    setIsOpen(false);
  }, [setIsOpen]);

  const toggle = useCallback(() => {
    if (onHomeRef.current) {
      setHomeFocusRequest((count) => count + 1);
      return;
    }
    if (isOpenRef.current) close();
    else open({ focus: true });
  }, [close, open]);

  const toggleExpanded = useCallback(() => {
    setIsExpandedState((current) => {
      const next = !current;
      if (enabledRef.current) writeStoredExpanded(next);
      return next;
    });
  }, []);

  const sendPrompt = useCallback(
    (text: string) => {
      setSessionMounted(true);
      setIsOpen(true);
      setFocusRequest((count) => count + 1);
      if (bridgeRef.current) {
        bridgeRef.current.sendPrompt(text);
      } else {
        pendingActionsRef.current.push({ kind: "sendPrompt", text });
      }
    },
    [setIsOpen]
  );

  const stagePrompt = useCallback(
    (prompt: RecommendationComposerPrompt) => {
      setSessionMounted(true);
      setIsOpen(true);
      setFocusRequest((count) => count + 1);
      if (bridgeRef.current) {
        bridgeRef.current.stagePrompt(prompt);
      } else {
        pendingActionsRef.current.push({ kind: "stagePrompt", prompt });
      }
    },
    [setIsOpen]
  );

  const setDraftText = useCallback(
    (text: string, entry?: ChatDraftEntry) => {
      setSessionMounted(true);
      setIsOpen(true);
      setFocusRequest((count) => count + 1);
      if (bridgeRef.current) {
        bridgeRef.current.setDraftText(text, entry);
      } else {
        pendingActionsRef.current.push({ entry, kind: "setDraftText", text });
      }
    },
    [setIsOpen]
  );

  const openInCommaBrowser = useCallback(
    (url: string, options?: { sourceId?: string | undefined }) => {
      setSessionMounted(true);
      if (bridgeRef.current?.conversationTarget) {
        bridgeRef.current.openInCommaBrowser(url, options);
      } else {
        pendingActionsRef.current.push({ kind: "openInCommaBrowser", options, url });
      }
    },
    []
  );

  const openConversationRef = useCallback((ref: ChatConversationRef) => {
    setSessionMounted(true);
    if (bridgeRef.current?.conversationTarget) {
      bridgeRef.current.openConversationRef(ref);
    } else {
      pendingActionsRef.current.push({ kind: "openConversationRef", ref });
    }
  }, []);

  const actions = useMemo<RouterChatFloatingActions>(
    () => ({
      close,
      enabled,
      open,
      openConversationRef,
      openInCommaBrowser,
      registerBridge,
      sendPrompt,
      setDraftText,
      stagePrompt,
      toggle,
      toggleExpanded,
    }),
    [
      close,
      enabled,
      open,
      openConversationRef,
      openInCommaBrowser,
      registerBridge,
      sendPrompt,
      setDraftText,
      stagePrompt,
      toggle,
      toggleExpanded,
    ]
  );

  const state = useMemo<RouterChatFloatingState>(
    () => ({ focusRequest, isExpanded, isOpen, sessionMounted }),
    [focusRequest, isExpanded, isOpen, sessionMounted]
  );

  return (
    <RouterChatFloatingActionsContext.Provider value={actions}>
      <RouterChatFloatingStateContext.Provider value={state}>
        <RouterChatFloatingBridgeMetaContext.Provider value={bridgeMeta}>
          <RouterChatHomeFocusContext.Provider value={homeFocusRequest}>
            {children}
          </RouterChatHomeFocusContext.Provider>
        </RouterChatFloatingBridgeMetaContext.Provider>
      </RouterChatFloatingStateContext.Provider>
    </RouterChatFloatingActionsContext.Provider>
  );
}

/** Monotonic counter bumped when a shell action asks to focus Home's embedded Router composer. */
export function useHomeRouterFocusRequest(): number {
  return useContext(RouterChatHomeFocusContext);
}

/** Stable Router actions; never renders again for open/expand/focus changes. */
export function useOptionalRouterChatFloatingActions(): RouterChatFloatingActions | null {
  return useContext(RouterChatFloatingActionsContext);
}

/** Router window state; for the floating host only. */
export function useOptionalRouterChatFloatingState(): RouterChatFloatingState | null {
  return useContext(RouterChatFloatingStateContext);
}

/** Bound conversation, staged prompts and workspace of the Router chat. */
export function useRouterChatFloatingBridgeMeta(): RouterChatFloatingBridgeMeta {
  return useContext(RouterChatFloatingBridgeMetaContext);
}

/**
 * Everything at once. Subscribes to all three contexts, so it renders again on
 * every Router change: prefer the narrow hooks above.
 */
export function useOptionalRouterChatFloating(): RouterChatFloatingContextValue | null {
  const actions = useContext(RouterChatFloatingActionsContext);
  const state = useContext(RouterChatFloatingStateContext);
  const meta = useContext(RouterChatFloatingBridgeMetaContext);
  return useMemo(
    () => (actions && state ? { ...actions, ...state, ...meta } : null),
    [actions, meta, state]
  );
}
