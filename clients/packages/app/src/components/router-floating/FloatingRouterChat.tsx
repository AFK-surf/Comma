import type { ChatDraftEntry } from "@comma/chat-contract";
import type { CommaSkill } from "@comma/core/api-schemas";
import {
  idleConversationChannelState,
  messageTaskPresentations,
  type ChatConversationRef,
} from "@comma/core/chat";
import { useCall } from "@comma/core-client";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import { uiClock } from "@comma/ui/clock";
import { CommaLogoAnimation } from "@comma/ui/components/comma-mascot";
import { Expand45Icon, Minimize45Icon, MinusIcon } from "@comma/ui/components/icons";
import {
  claimToastObstructionRight,
  releaseToastObstructionRight,
  toast,
} from "@comma/ui/components/toast";
import { appKeybindingKeycaps } from "@comma/ui/components/settings-shortcut";
import { Tooltip } from "@comma/ui/components/tooltip";
import {
  memo,
  useCallback,
  useEffect,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
} from "react";
import { Button as AriaButton } from "react-aria-components";
import { beginCommaMessageSend } from "../../analytics/client";
import { useActiveWorkspace } from "../activeWorkspace";
import { useChatSidebarActions } from "../chat-sidebar/ChatSidebarContext";
import { isStaleChatSessionError, useChatRegistry } from "../chat/ChatProvider";
import {
  fixedDraftSource,
  useComposerDraftSelector,
  type ConversationViewState,
} from "../chat/composer/conversationDraft";
import {
  createChatDraftSnippet,
  useConversationDraftSnippets,
} from "../chat/composer/draftSnippets";
import {
  ConversationView,
  type ComposerDraftRequest,
  type ConversationComposerPresentation,
  type ConversationViewActions,
} from "../chat/conversation/ConversationView";
import { acceptedSendPromise } from "../chat/conversation/sendAcceptance";
import { useConversation } from "../chat/conversation/useConversation";
import {
  resolveWorkspaceChat,
  useWorkspaceChat,
  type WorkspaceChatState,
} from "../chat/useWorkspaceChat";
import { useWorkspaceSkills } from "../chat/useWorkspaceSkills";
import { CommaProductMark } from "../CommaProductMark";
import { finishHiddenSurfaceMotion } from "../commaSurfaceMotion";
import { useSelectionAsideWhilePaused } from "../commaSurfacePause";
import { isMailPreviewLink, isStillfailChatLink } from "../links/useLinkPreview";
import { useOnboardingOpen } from "../onboarding/onboardingPresence";
import { useOnboardingAhead } from "../onboarding/useOnboardingAhead";
import type { RecommendationComposerPrompt } from "../recommendations/briefingShared";
import { useOpenPendingScreen } from "../remote-screen/pendingScreen";
import { useRouterDisplayName } from "../router-identity/RouterIdentityProvider";
import { useCommaSettingsOverlay } from "../settingsOverlay";
import {
  useCommaCenterStatus,
  useHomeTabUnreadCount,
} from "../sidebar/CommaCenterStatusContext";
import { useOptionalAppShortcutBinding } from "../shortcuts/commaAppShortcuts";
import {
  useOptionalRouterChatFloatingActions,
  useOptionalRouterChatFloatingState,
} from "./RouterChatFloatingContext";

const noSkills: CommaSkill[] = [];
const FLOATING_ROUTER_TOAST_CLAIM_ID = "comma-floating-router";

function hasDraftText(draft: string) {
  return draft.length > 0;
}

function FloatingRouterResolutionFeedback({
  onRetry,
  pendingError,
  workspaceState,
}: {
  onRetry: () => unknown;
  pendingError: string | undefined;
  workspaceState: WorkspaceChatState;
}) {
  const messages = useCommaMessages();
  const onboardingOpen = useOnboardingOpen();
  const heldBack = useRef(onboardingOpen);
  const status = workspaceState.status;

  const sendError =
    status === "loading" || status === "ready" ? pendingError : undefined;
  useEffect(() => {
    if (!sendError) return undefined;
    const toastId = toast.error(sendError, {
      duration: Number.POSITIVE_INFINITY,
      testId: "home-pending-error",
    });
    return () => {
      toast.dismiss(toastId);
    };
  }, [sendError]);

  useEffect(() => {
    if (onboardingOpen) {
      heldBack.current = true;
      return undefined;
    }
    if (heldBack.current) {
      heldBack.current = false;
      if (status === "provisioning" || status === "error") {
        onRetry();
        return undefined;
      }
    }
    const retry = { label: messages.common_retry(), onPress: onRetry };
    let toastId: string | number;
    if (status === "provisioning") {
      toastId = toast.info(messages.home_workspace_preparing(), {
        actions: [retry],
        testId: "workspace-resolution",
      });
    } else if (status === "error" || status === "hidden") {
      toastId = toast.error(
        status === "error" ? messages.chat_unavailable() : messages.home_no_workspace(),
        {
          actions: [retry],
          testId: "workspace-resolution",
        }
      );
    } else if (status === "unauthorized") {
      toastId = toast.error(messages.chat_unauthorized(), {
        duration: Number.POSITIVE_INFINITY,
        testId: "workspace-resolution",
      });
    } else {
      return undefined;
    }
    return () => {
      toast.dismiss(toastId);
    };
  }, [messages, onRetry, onboardingOpen, status]);

  return null;
}

export interface FloatingRouterChatHostProps {
  /** Workspace forced by the current Home URL search param, if any. */
  workspaceId?: string | undefined;
  /** Hand-over draft from a URL or Raycast link. */
  requestedDraft?: string | undefined;
  requestedDraftEntry?: ChatDraftEntry | undefined;
  onRequestedDraftTaken?: (() => void) | undefined;
}

/**
 * Live Router chat session mounted lazily the first time the user opens the
 * floating launcher or triggers a Router action, then retained across closes
 * and page switches so scroll, drafts, and streams persist.
 */
const FloatingRouterChatSession = memo(function FloatingRouterChatSession({
  focusRequest,
  isOpen,
  onRequestedDraftTaken,
  requestedDraft,
  requestedDraftEntry,
  routeWorkspaceId,
  settingsOpen,
}: {
  focusRequest: number;
  isOpen: boolean;
  onRequestedDraftTaken?: (() => void) | undefined;
  requestedDraft?: string | undefined;
  requestedDraftEntry?: ChatDraftEntry | undefined;
  routeWorkspaceId?: string | undefined;
  settingsOpen: boolean;
}) {
  const registerBridge = useOptionalRouterChatFloatingActions()?.registerBridge;
  const locale = useCommaLocale();
  const messages = useCommaMessages();
  const registry = useChatRegistry();
  const call = useCall();

  const activeWorkspace = useActiveWorkspace(!routeWorkspaceId);
  const effectiveWorkspaceId = routeWorkspaceId ?? activeWorkspace?.workspace?.id;
  const workspaceUndetermined =
    !routeWorkspaceId &&
    Boolean(activeWorkspace?.selected) &&
    (activeWorkspace?.status !== "ready" || !activeWorkspace.workspace);
  // Only activate the workspace when an explicit `?workspace=` URL asks for it;
  // opening Router Chat from /tasks or /inbox must not rip a multi-workspace
  // user's selected workspace out from under the visible page.
  const chat = useWorkspaceChat({
    activateWorkspace: Boolean(routeWorkspaceId),
    routeWorkspaceId,
  });
  const rememberedTarget = registry.getHomeConversationTarget();
  const retainedConversationTarget = workspaceUndetermined
    ? undefined
    : !effectiveWorkspaceId || rememberedTarget?.workspaceId === effectiveWorkspaceId
      ? rememberedTarget
      : undefined;

  const [pendingDraft, setPendingDraft] = useState("");
  const [pendingDraftEntry, setPendingDraftEntry] = useState<ChatDraftEntry>();
  const [pendingError, setPendingError] = useState<string | undefined>();
  const [pendingSend, setPendingSend] = useState(false);
  const workspaceBusy = chat.state.status === "provisioning" || workspaceUndetermined;
  const noWorkspaceMessage = messages.home_no_workspace();

  useLayoutEffect(() => {
    if (
      chat.state.status !== "hidden" &&
      chat.state.status !== "unauthorized" &&
      chat.state.status !== "provisioning"
    ) {
      return;
    }
    const target = registry.getHomeConversationTarget();
    if (target) {
      registry.retireHomeConversationTarget(target.groupId, target.conversationId);
    }
  }, [chat.state.status, registry]);

  const sendPendingDraft = async (value: string) => {
    const text = value.trim();
    if (!text || pendingSend || workspaceBusy) return;

    setPendingSend(true);
    setPendingError(undefined);
    setPendingDraft("");
    const draftEntry = pendingDraftEntry;
    setPendingDraftEntry(undefined);
    const attempt = registry.beginAttempt();
    let sendAccepted = false;
    let observableSend = false;
    let boundary: "server" | "runtime" | "dispatch" = "server";
    const finishAnalytics = beginCommaMessageSend("home");

    try {
      await attempt.run(async (signal) => {
        const sendWorkspaceId =
          routeWorkspaceId ??
          (activeWorkspace?.selected ? effectiveWorkspaceId : undefined);
        const expectedWorkspaceId = routeWorkspaceId ?? effectiveWorkspaceId;
        const resolution = await resolveWorkspaceChat({
          core: registry.core,
          ...(sendWorkspaceId
            ? { workspaceId: sendWorkspaceId, exactWorkspace: true }
            : {}),
          locale,
          session: registry.productLease,
          signal,
        });
        if (
          resolution.status !== "ready" ||
          (expectedWorkspaceId && resolution.workspaceId !== expectedWorkspaceId)
        ) {
          throw new Error(noWorkspaceMessage);
        }

        const lease = attempt.retain(
          resolution.workspaceId,
          resolution.groupId,
          resolution.conversation.id
        );
        const pendingIds = new Set(
          lease.channel.getSnapshot().pending.map((pending) => pending.clientRequestId)
        );
        try {
          boundary = "dispatch";
          if (draftEntry) await lease.channel.setDraft(text, draftEntry);
          const send = lease.channel.send(text);
          const admission = acceptedSendPromise(send);
          boundary = admission ? "runtime" : "server";
          observableSend = Boolean(
            admission ||
            (send && typeof (send as PromiseLike<unknown>).then === "function")
          );
          await (admission ?? send);
          sendAccepted = true;
        } catch (error) {
          if (!isStaleChatSessionError(error) && attempt.isCurrent()) {
            sendAccepted = lease.channel
              .getSnapshot()
              .pending.some((pending) => !pendingIds.has(pending.clientRequestId));
          }
          throw error;
        }
      });
      if (observableSend && attempt.isCurrent()) finishAnalytics("accepted", boundary);
    } catch (error) {
      if (attempt.isCurrent() && !isStaleChatSessionError(error))
        finishAnalytics("failed", boundary, error);
      if (attempt.isCurrent() && !sendAccepted && !isStaleChatSessionError(error)) {
        setPendingDraft(text);
        setPendingDraftEntry(draftEntry);
        setPendingError(
          error instanceof Error && error.message === noWorkspaceMessage
            ? noWorkspaceMessage
            : messages.chat_unavailable()
        );
      }
    } finally {
      const updateCurrentRoute = attempt.isCurrent();
      attempt.release();
      if (updateCurrentRoute) setPendingSend(false);
    }
  };

  const sendPendingDraftRef = useRef(sendPendingDraft);
  sendPendingDraftRef.current = sendPendingDraft;
  const handleSendPending = useCallback(
    (value: string) => sendPendingDraftRef.current(value),
    []
  );
  const handleDraftChange = useCallback((draft: string, entry?: ChatDraftEntry) => {
    setPendingError(undefined);
    setPendingDraft(draft);
    setPendingDraftEntry((before) => (draft.trim() ? (entry ?? before) : undefined));
  }, []);
  const handlePendingErrorClear = useCallback(() => setPendingError(undefined), []);

  const expectedWorkspaceId = routeWorkspaceId ?? effectiveWorkspaceId;
  const readyChat =
    chat.state.status === "ready" &&
    (!expectedWorkspaceId || chat.state.workspaceId === expectedWorkspaceId)
      ? chat.state
      : undefined;
  const retainedMatchesWorkspace =
    retainedConversationTarget &&
    (!expectedWorkspaceId ||
      retainedConversationTarget.workspaceId === expectedWorkspaceId)
      ? retainedConversationTarget
      : undefined;
  const useRetained =
    !readyChat && (chat.state.status === "loading" || chat.state.status === "error");
  // Keyed on the identifiers alone: a loading -> ready handover of the same
  // conversation keeps the same object, so nothing downstream renders again.
  const targetSource = readyChat
    ? {
        conversationId: readyChat.conversation.id,
        groupId: readyChat.groupId,
        workspaceId: readyChat.workspaceId,
      }
    : useRetained
      ? retainedMatchesWorkspace
      : undefined;
  const targetConversationId = targetSource?.conversationId;
  const targetGroupId = targetSource?.groupId;
  const targetWorkspaceId = targetSource?.workspaceId;
  const conversationTarget = useMemo(
    () =>
      targetConversationId && targetGroupId && targetWorkspaceId
        ? {
            conversationId: targetConversationId,
            groupId: targetGroupId,
            workspaceId: targetWorkspaceId,
          }
        : undefined,
    [targetConversationId, targetGroupId, targetWorkspaceId]
  );
  const conversationSummary = readyChat
    ? readyChat.conversation
    : retainedMatchesWorkspace?.summary;

  const conversationId = conversationTarget?.conversationId;
  const groupId = conversationTarget?.groupId;
  const workspaceId = conversationTarget?.workspaceId;
  const conversation = useConversation(workspaceId, groupId, conversationId);
  // The skill catalog feeds only the composer's mention menu: no subscription
  // while the window is closed.
  const skills = useWorkspaceSkills(isOpen ? (workspaceId ?? "") : "");
  const {
    getActiveHost,
    openBrowser,
    openChat,
    openMailPreview,
    openStillfailPreview,
  } = useChatSidebarActions();

  useOpenPendingScreen(
    conversationId && groupId && workspaceId
      ? { conversationId, groupId, workspaceId }
      : undefined
  );

  useLayoutEffect(() => {
    if (!workspaceId || !groupId || !conversationId) return;
    registry.rememberHomeConversationTarget(
      workspaceId,
      groupId,
      conversationId,
      conversationSummary
    );
  }, [conversationId, conversationSummary, groupId, registry, workspaceId]);

  // Keep Tasks / Inbox / Home daily to-dos updated in real time the instant the
  // floating Router creates a new Task, complementing the workspace SSE stream.
  const seenRouterTaskRefs = useRef<{
    conversationId: string | undefined;
    hydrated: boolean;
    ids: Set<string>;
  }>({
    conversationId: undefined,
    hydrated: false,
    ids: new Set(),
  });
  useEffect(() => {
    if (!workspaceId || !conversationId) return;
    const tracker = seenRouterTaskRefs.current;
    if (tracker.conversationId !== conversationId) {
      tracker.conversationId = conversationId;
      tracker.hydrated = false;
      tracker.ids = new Set();
    }
    const presented = messageTaskPresentations(conversation.state.messages);
    const currentIds = new Set<string>();
    for (const entry of presented.values()) {
      for (const task of entry.tasks) {
        if (task.conversationId) currentIds.add(task.conversationId);
      }
    }
    if (!tracker.hydrated) {
      if (conversation.state.status !== "ready") return;
      tracker.hydrated = true;
      tracker.ids = currentIds;
      return;
    }
    const newlyCreated: string[] = [];
    for (const id of currentIds) {
      if (!tracker.ids.has(id)) {
        tracker.ids.add(id);
        newlyCreated.push(id);
      }
    }
    if (newlyCreated.length === 0) return;
    void call("tasks.refresh", {
      conversations: newlyCreated,
      workspace: workspaceId,
    }).catch(() => undefined);
  }, [
    call,
    conversation.state.messages,
    conversation.state.status,
    conversationId,
    workspaceId,
  ]);

  const [composerDraftRequest, setComposerDraftRequest] =
    useState<ComposerDraftRequest>();
  const [localFocusRequest, setLocalFocusRequest] = useState(0);
  const combinedFocusRequest = focusRequest + localFocusRequest;

  useEffect(() => {
    if (!requestedDraft) return;
    setComposerDraftRequest({
      text: requestedDraft,
      ...(requestedDraftEntry ? { entry: requestedDraftEntry } : {}),
    });
    onRequestedDraftTaken?.();
  }, [onRequestedDraftTaken, requestedDraft, requestedDraftEntry]);

  const handleOpenConversationRef = useCallback(
    (conversationRef: ChatConversationRef) => {
      if (
        conversationRef.kind !== "agent_task" ||
        !conversationId ||
        !groupId ||
        !workspaceId
      ) {
        return;
      }
      const host = getActiveHost() ?? { conversationId, groupId, workspaceId };
      openChat(host, {
        conversationId: conversationRef.conversationId,
        groupId: conversationRef.groupId ?? groupId,
        kind: "agent_task",
        title: conversationRef.title,
        workspaceId,
      });
    },
    [conversationId, getActiveHost, groupId, openChat, workspaceId]
  );

  const handleOpenInCommaBrowser = useCallback(
    (url: string, options?: { sourceId?: string | undefined }) => {
      if (!conversationId || !groupId || !workspaceId) return;
      const host = getActiveHost() ?? { conversationId, groupId, workspaceId };
      if (isStillfailChatLink(url)) {
        openStillfailPreview(host, {
          id: url.trim(),
          href: url.trim(),
          workspaceId,
        });
        return;
      }
      if (isMailPreviewLink(url)) {
        openMailPreview(host, {
          id: url.trim(),
          href: url.trim(),
          ...(options?.sourceId ? { sourceId: options.sourceId } : {}),
          workspaceId,
        });
        return;
      }
      openBrowser(host, { url });
    },
    [
      conversationId,
      getActiveHost,
      groupId,
      openBrowser,
      openMailPreview,
      openStillfailPreview,
      workspaceId,
    ]
  );

  const composerDraftSnippets = useConversationDraftSnippets(conversationId);
  const { setItems: setComposerSnippets } = composerDraftSnippets;
  const stagedPromptTexts = useMemo(
    () => new Set(composerDraftSnippets.items.map((snippet) => snippet.text)),
    [composerDraftSnippets.items]
  );

  const handleStagePrompt = useCallback(
    (prompt: RecommendationComposerPrompt) => {
      handlePendingErrorClear();
      setComposerSnippets((current) =>
        current.some((snippet) => snippet.text === prompt.text)
          ? current
          : [...current, createChatDraftSnippet({ ...prompt, kind: "routine" })]
      );
      setLocalFocusRequest((count) => count + 1);
    },
    [handlePendingErrorClear, setComposerSnippets]
  );

  const handleSetDraftText = useCallback(
    (text: string, entry?: ChatDraftEntry) => {
      handlePendingErrorClear();
      setComposerDraftRequest({
        text,
        ...(entry ? { entry } : {}),
      });
      setLocalFocusRequest((count) => count + 1);
    },
    [handlePendingErrorClear]
  );

  const channelHasDraft = useComposerDraftSelector(
    conversation.draftSource,
    hasDraftText
  );
  useEffect(() => {
    if (
      !conversationTarget ||
      !pendingDraft ||
      channelHasDraft ||
      !conversation.channel
    ) {
      return;
    }
    if (pendingDraftEntry)
      conversation.channel.setDraft(pendingDraft, pendingDraftEntry);
    else conversation.channel.setDraft(pendingDraft);
    setPendingDraft("");
    setPendingDraftEntry(undefined);
  }, [
    channelHasDraft,
    conversation.channel,
    conversationTarget,
    pendingDraft,
    pendingDraftEntry,
  ]);

  const isBound = Boolean(conversationTarget);
  const {
    answerQuestion,
    attachConversationFiles,
    attachFiles,
    channel,
    discard,
    pickAttachments,
    previewLocalFile,
    refresh,
    removeAttachment,
    retry,
    retryAttachment,
    send,
    setDraft,
  } = conversation;
  const actions = useMemo<ConversationViewActions>(
    () =>
      isBound
        ? {
            ...(channel ? { attachFiles } : {}),
            ...(channel && attachConversationFiles ? { attachConversationFiles } : {}),
            ...(channel && pickAttachments ? { pickAttachments } : {}),
            ...(channel && previewLocalFile ? { previewLocalFile } : {}),
            discard,
            refresh,
            removeAttachment,
            retry,
            retryAttachment,
            answerQuestion,
            send: (text, options) => {
              handlePendingErrorClear();
              return send(text, options);
            },
            setDraft: (draft, entry) => {
              handlePendingErrorClear();
              return entry ? setDraft(draft, entry) : setDraft(draft);
            },
          }
        : {
            discard: () => undefined,
            refresh: chat.retry,
            removeAttachment: () => undefined,
            retry: () => undefined,
            retryAttachment: () => undefined,
            send: handleSendPending,
            tracksSendAnalytics: true,
            setDraft: handleDraftChange,
          },
    [
      answerQuestion,
      attachConversationFiles,
      attachFiles,
      channel,
      chat.retry,
      discard,
      handleDraftChange,
      handlePendingErrorClear,
      handleSendPending,
      isBound,
      pickAttachments,
      previewLocalFile,
      refresh,
      removeAttachment,
      retry,
      retryAttachment,
      send,
      setDraft,
    ]
  );

  const handleSendPrompt = useCallback(
    (text: string) => void actions.send(text),
    [actions]
  );

  // Re-registering only updates the bridge; the provider keeps its data
  // fields when they did not change. Unregister once, on unmount.
  useLayoutEffect(() => {
    registerBridge?.({
      conversationTarget,
      openConversationRef: handleOpenConversationRef,
      openInCommaBrowser: handleOpenInCommaBrowser,
      sendPrompt: handleSendPrompt,
      setDraftText: handleSetDraftText,
      stagePrompt: handleStagePrompt,
      stagedPromptTexts,
      workspaceId: workspaceId ?? effectiveWorkspaceId,
    });
  }, [
    conversationTarget,
    effectiveWorkspaceId,
    handleOpenConversationRef,
    handleOpenInCommaBrowser,
    handleSendPrompt,
    handleSetDraftText,
    handleStagePrompt,
    registerBridge,
    stagedPromptTexts,
    workspaceId,
  ]);
  useLayoutEffect(() => {
    if (!registerBridge) return undefined;
    return () => registerBridge(null);
  }, [registerBridge]);

  const state: ConversationViewState = isBound
    ? conversation.state
    : idleConversationChannelState;
  const pendingDraftSource = useMemo(
    () => fixedDraftSource(pendingDraft),
    [pendingDraft]
  );
  const draftSource =
    isBound && !(pendingDraft && !channelHasDraft)
      ? conversation.draftSource
      : pendingDraftSource;
  const workspaceSubmitBlocked =
    !isBound &&
    (chat.state.status === "error" ||
      chat.state.status === "provisioning" ||
      chat.state.status === "hidden" ||
      chat.state.status === "unauthorized");
  const composerPlaceholder =
    chat.state.status === "provisioning"
      ? messages.home_workspace_preparing_placeholder()
      : undefined;
  const composerPresentation = useMemo<ConversationComposerPresentation>(
    () => ({
      disabled: pendingSend,
      draftRequest: composerDraftRequest,
      focusRequest: combinedFocusRequest,
      snippets: composerDraftSnippets,
      feedback: (
        <FloatingRouterResolutionFeedback
          onRetry={chat.retry}
          pendingError={pendingError}
          workspaceState={chat.state}
        />
      ),
      ...(composerPlaceholder ? { placeholder: composerPlaceholder } : {}),
      submitDisabled: pendingSend || workspaceSubmitBlocked,
    }),
    [
      chat.retry,
      chat.state,
      combinedFocusRequest,
      composerDraftRequest,
      composerDraftSnippets,
      composerPlaceholder,
      pendingError,
      pendingSend,
      workspaceSubmitBlocked,
    ]
  );

  return (
    <ConversationView
      actions={actions}
      composerPresentation={composerPresentation}
      draftSource={draftSource}
      groupId={groupId}
      live
      onOpenConversationRef={handleOpenConversationRef}
      onOpenInCommaBrowser={handleOpenInCommaBrowser}
      skills={isBound ? skills : noSkills}
      state={state}
      surfaceActive={isOpen && !settingsOpen}
      variant="home"
      workspaceId={workspaceId}
    />
  );
});

/** Longest open/close transition in router-floating.css, plus one frame. */
const ROUTER_WINDOW_SETTLE_MS = 220;

/**
 * Persistent cross-page Router Chat launcher (44px circular button) and the
 * floating Router window anchored at the bottom-right corner. The two are
 * siblings: the window has a fixed size and opens and closes with opacity and
 * transform only, so the compositor runs the motion and the conversation
 * inside never lays out again while it plays.
 */
export const FloatingRouterChatHost = memo(function FloatingRouterChatHost({
  onRequestedDraftTaken,
  requestedDraft,
  requestedDraftEntry,
  workspaceId: routeWorkspaceId,
}: FloatingRouterChatHostProps) {
  const actions = useOptionalRouterChatFloatingActions();
  const routerState = useOptionalRouterChatFloatingState();
  const messages = useCommaMessages();
  const routerDisplayName = useRouterDisplayName();
  const centerStatus = useCommaCenterStatus();
  const { open: settingsOpen } = useCommaSettingsOverlay();
  const onboardingAhead = useOnboardingAhead();
  const openShortcut = useOptionalAppShortcutBinding("toggle-comma-chat");

  const isOpen = routerState?.isOpen ?? false;
  const isExpanded = routerState?.isExpanded ?? false;
  const sessionMounted = routerState?.sessionMounted ?? false;
  const focusRequest = routerState?.focusRequest ?? 0;
  const replying = centerStatus.kind === "typing";
  const unreadCount = useHomeTabUnreadCount(
    isOpen && !settingsOpen && !onboardingAhead
  );
  const unreadVisible = unreadCount > 0 && !isOpen;
  const lastUnreadCountRef = useRef(0);
  if (unreadCount > 0) {
    lastUnreadCountRef.current = unreadCount;
  }
  const badgeNumber = unreadCount > 0 ? unreadCount : lastUnreadCountRef.current;
  const badgeText =
    badgeNumber > 99 ? "99+" : badgeNumber > 0 ? String(badgeNumber) : "";

  const lastOpenedRouteWorkspace = useRef<string | undefined>(undefined);
  useEffect(() => {
    if (!routeWorkspaceId || lastOpenedRouteWorkspace.current === routeWorkspaceId) {
      return;
    }
    lastOpenedRouteWorkspace.current = routeWorkspaceId;
    actions?.open({ focus: true });
  }, [actions, routeWorkspaceId]);

  useEffect(() => {
    if (!requestedDraft) return;
    actions?.open({ focus: true });
  }, [actions, requestedDraft]);

  // Mount the conversation lazily on the first open (never at cold startup)
  // and synchronously on open so view-only deterministic replay stays in lockstep.
  const wantsPanel = Boolean(
    sessionMounted || isOpen || requestedDraft || routeWorkspaceId
  );
  const [hasMountedPanel, setHasMountedPanel] = useState(wantsPanel);
  if (wantsPanel && !hasMountedPanel) {
    setHasMountedPanel(true);
  }

  // Once closed and the exit transition has played, skip the window's
  // rendering entirely. Only `content-visibility` is used: `visibility` is
  // inherited and would restyle the whole conversation subtree.
  const [settledClosed, setSettledClosed] = useState(!isOpen);
  if (isOpen && settledClosed) {
    setSettledClosed(false);
  }

  const windowRef = useRef<HTMLElement | null>(null);
  const stageRef = useRef<HTMLDivElement | null>(null);
  const triggerRef = useRef<HTMLButtonElement | null>(null);
  const [closeTooltipOpen, setCloseTooltipOpen] = useState(false);

  useEffect(() => {
    const node = windowRef.current;
    if (!node || isOpen || settledClosed) return undefined;
    const reduced =
      document.documentElement.dataset.commaReducedMotion === "true" ||
      (typeof window !== "undefined" &&
        window.matchMedia?.("(prefers-reduced-motion: reduce)").matches);
    if (reduced) {
      setSettledClosed(true);
      return undefined;
    }
    const settle = () => setSettledClosed(true);
    const onTransitionEnd = (event: TransitionEvent) => {
      if (event.target === node && event.propertyName === "opacity") settle();
    };
    node.addEventListener("transitionend", onTransitionEnd);
    node.addEventListener("transitioncancel", onTransitionEnd);
    const cancelFallback = uiClock.after(ROUTER_WINDOW_SETTLE_MS, settle);
    return () => {
      node.removeEventListener("transitionend", onTransitionEnd);
      node.removeEventListener("transitioncancel", onTransitionEnd);
      cancelFallback();
    };
  }, [isOpen, settledClosed]);

  useEffect(() => {
    if (settledClosed && stageRef.current) {
      finishHiddenSurfaceMotion(stageRef.current);
    }
  }, [settledClosed]);

  useSelectionAsideWhilePaused(stageRef, hasMountedPanel && !isOpen);

  // Keep bottom-right overlays (toasts, Drive transfer panel) stepped clear of
  // the floating Router window while it is open. When collapsed to the 44px
  // circular button, release the claim so overlays above the button's row keep
  // their corner.
  useLayoutEffect(() => {
    if (!isOpen) {
      releaseToastObstructionRight(FLOATING_ROUTER_TOAST_CLAIM_ID);
      return undefined;
    }
    claimToastObstructionRight(FLOATING_ROUTER_TOAST_CLAIM_ID, isExpanded ? 756 : 436);
    return () => {
      releaseToastObstructionRight(FLOATING_ROUTER_TOAST_CLAIM_ID);
    };
  }, [isExpanded, isOpen]);

  // Listen on window (bubble phase, after React #root popovers) and yield when
  // Settings, any modal/menu/notifications popover, or an inner reply thread
  // owns Escape first — otherwise Escape collapses the floating Router whether
  // focus is inside it or on the underlying page. While the collapse button's
  // own "Esc" tooltip is visible, also intercept before React Aria's tooltip
  // capture listener so pressing Esc closes the window on the first press.
  useEffect(() => {
    const node = windowRef.current;
    if (!node || !isOpen || settingsOpen) return undefined;
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.key !== "Escape" || event.defaultPrevented || event.isComposing) {
        return;
      }
      if (node.querySelector(".comma-chat-reply-thread")) return;
      if (
        document.querySelector(
          '[role="dialog"], [role="alertdialog"], [data-slot="menu-popover"]:not([data-exiting]), [data-slot="dropdown-popover"]:not([data-exiting])'
        )
      ) {
        return;
      }
      if (
        event.target instanceof Element &&
        event.target.closest(
          '[data-testid="notifications-popover"][data-open="true"], [data-testid="notifications-bell"]'
        )
      ) {
        return;
      }
      event.preventDefault();
      event.stopImmediatePropagation();
      setCloseTooltipOpen(false);
      actions?.close();
      triggerRef.current?.focus();
    };
    window.addEventListener("keydown", onKeyDown, closeTooltipOpen);
    return () => window.removeEventListener("keydown", onKeyDown, closeTooltipOpen);
  }, [actions, closeTooltipOpen, isOpen, settingsOpen]);

  const windowTitle = messages.router_floating_title();
  const triggerLabel =
    unreadCount > 0 && !isOpen
      ? messages.router_chat_open_unread({
          count: unreadCount,
          name: routerDisplayName,
        })
      : messages.router_chat_open({ name: routerDisplayName });

  return (
    <div
      className="comma-router-floating-layer"
      data-open={isOpen ? "true" : "false"}
      data-testid="floating-router-layer"
    >
      <div
        aria-hidden={isOpen ? true : undefined}
        className="comma-router-trigger-host"
        data-open={isOpen ? "true" : "false"}
        inert={isOpen || undefined}
      >
        <Tooltip
          content={triggerLabel}
          isDisabled={isOpen}
          placement="left"
          {...(openShortcut ? { shortcut: appKeybindingKeycaps(openShortcut) } : {})}
        >
          <AriaButton
            aria-expanded={isOpen}
            aria-label={triggerLabel}
            className="comma-router-trigger"
            data-open={isOpen ? "true" : "false"}
            data-replying={replying ? "true" : "false"}
            data-testid="floating-router-button"
            excludeFromTabOrder={isOpen}
            onPress={() => {
              if (!isOpen) actions?.open({ focus: true });
            }}
            ref={triggerRef}
          >
            <span className="comma-router-fab-glyph" aria-hidden="true">
              {replying && !isOpen ? (
                <CommaLogoAnimation size={20} />
              ) : (
                <CommaProductMark className="size-5" />
              )}
            </span>
          </AriaButton>
        </Tooltip>
        {/* iOS RouterBadgeOverlay-style top-trailing rim count badge. */}
        <span
          aria-hidden="true"
          className="comma-router-fab-badge"
          data-count={unreadCount}
          data-visible={unreadVisible ? "true" : "false"}
          data-testid="floating-router-unread"
        >
          {badgeText}
        </span>
      </div>

      <section
        aria-hidden={isOpen ? undefined : true}
        aria-label={windowTitle}
        className="comma-router-shell"
        data-expanded={isExpanded ? "true" : "false"}
        data-open={isOpen ? "true" : "false"}
        data-replying={replying ? "true" : "false"}
        data-testid="floating-router-window"
        inert={isOpen ? undefined : true}
        ref={windowRef}
      >
        <div
          className="comma-router-window-stage"
          data-comma-surface-paused={isOpen ? undefined : "true"}
          data-open={isOpen ? "true" : "false"}
          ref={stageRef}
          style={!isOpen && settledClosed ? { contentVisibility: "hidden" } : undefined}
        >
          <header className="comma-router-popover-header">
            <div className="comma-router-popover-identity">
              <span className="comma-router-popover-mark" aria-hidden="true">
                {replying && isOpen ? (
                  <CommaLogoAnimation size={16} />
                ) : (
                  <CommaProductMark className="size-4" />
                )}
              </span>
              <span className="comma-router-popover-title">{windowTitle}</span>
            </div>

            <div className="comma-router-popover-controls">
              <Tooltip
                content={
                  isExpanded
                    ? messages.router_chat_restore()
                    : messages.router_chat_expand()
                }
                placement="top"
              >
                <AriaButton
                  aria-label={
                    isExpanded
                      ? messages.router_chat_restore()
                      : messages.router_chat_expand()
                  }
                  className="comma-router-header-btn"
                  data-testid="floating-router-expand"
                  onPress={() => actions?.toggleExpanded()}
                >
                  {isExpanded ? (
                    <Minimize45Icon aria-hidden className="size-3.5" />
                  ) : (
                    <Expand45Icon aria-hidden className="size-3.5" />
                  )}
                </AriaButton>
              </Tooltip>

              <Tooltip
                content={messages.router_chat_close({ name: windowTitle })}
                isDisabled={!isOpen}
                onOpenChange={setCloseTooltipOpen}
                placement="top"
                shortcut="Esc"
              >
                <AriaButton
                  aria-label={messages.router_chat_close({ name: windowTitle })}
                  className="comma-router-header-btn"
                  data-testid="floating-router-close"
                  onPress={() => actions?.close()}
                >
                  <MinusIcon aria-hidden className="size-3.5" />
                </AriaButton>
              </Tooltip>
            </div>
          </header>

          <div className="comma-router-popover-body">
            {hasMountedPanel ? (
              <FloatingRouterChatSession
                focusRequest={focusRequest}
                isOpen={isOpen}
                onRequestedDraftTaken={onRequestedDraftTaken}
                requestedDraft={requestedDraft}
                requestedDraftEntry={requestedDraftEntry}
                routeWorkspaceId={routeWorkspaceId}
                settingsOpen={settingsOpen}
              />
            ) : null}
          </div>
        </div>
      </section>
    </div>
  );
});
