import { HomeCallControl, useDesktopCallEnabled } from "./voice/DesktopCall";
import { useOpenPendingScreen } from "./remote-screen/pendingScreen";
import {
  createChatDraftSnippet,
  useConversationDraftSnippets,
} from "./chat/composer/draftSnippets";
import { beginCommaMessageSend } from "../analytics/client";
import { acceptedSendPromise } from "./chat/conversation/sendAcceptance";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import {
  memo,
  useCallback,
  useEffect,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  type ReactNode,
  useContext,
} from "react";
import { toast } from "@comma/ui/components/toast";
import type { CommaConversation, CommaSkill } from "@comma/core/api-schemas";
import { HomeTasksRail, HomeTasksRailLoading } from "./home/HomeTasksRail";
import type { TaskViewModel } from "./tasks/useWorkspaceTasks";
import { useHomeRailFolded } from "./home/HomeRailFolds";
import { HomeRailCollapseHandle } from "./home/HomeRailHandle";
import { AppIcon, type AppIconName } from "./icons";
import {
  useChatSidebarActions,
  useRegisterChatSidebarHost,
} from "./chat-sidebar/ChatSidebarContext";
import { isMailPreviewLink, isStillfailChatLink } from "./links/useLinkPreview";
import type { ChatDraftEntry } from "@comma/chat-contract";
import {
  ConversationView,
  type ComposerDraftRequest,
  type ConversationComposerPresentation,
  type ConversationViewActions,
} from "./chat/conversation/ConversationView";
import {
  idleConversationChannelState,
  type ChatConversationRef,
} from "@comma/core/chat";
import {
  fixedDraftSource,
  useComposerDraftSelector,
  type ComposerDraftSource,
  type ConversationViewState,
} from "./chat/composer/conversationDraft";
import { isStaleChatSessionError, useChatRegistry } from "./chat/ChatProvider";
import { useActiveWorkspace, useWorkspaceCapabilityInScope } from "./activeWorkspace";
import {
  resolveWorkspaceChat,
  useWorkspaceChat,
  type WorkspaceChatState,
} from "./chat/useWorkspaceChat";
import { traceCommaNav } from "../devtools/commaNavTrace";
import { useConversation } from "./chat/conversation/useConversation";
import { useWorkspaceSkills } from "./chat/useWorkspaceSkills";
import { CommaAuthContext } from "./auth-context";
import { useOnboardingHandoff } from "./onboarding/onboardingHandoff";
import { useOnboardingOpen } from "./onboarding/onboardingPresence";
import { useOnboardingAhead } from "./onboarding/useOnboardingAhead";
import { getUserDisplayName } from "./UserAvatar";
import {
  RecommendationRail,
  type RecommendationComposerPrompt,
} from "./recommendations/RecommendationRail";

// Rail geometry updates do not change the conversation or its data sources.
export const HomeRoute = memo(function HomeRoute({
  onConnectApps,
  onRequestedDraftTaken,
  requestedDraft,
  requestedDraftEntry,
  surfaceActive = true,
  workspaceId,
}: {
  onConnectApps?: (() => void) | undefined;
  /** Called once Home has taken `requestedDraft` into its composer. */
  onRequestedDraftTaken?: (() => void) | undefined;
  /** Text another page hands to the composer, such as a skill's "Try in Chat". */
  requestedDraft?: string | undefined;
  /** Where `requestedDraft` was written when not in this app (a Raycast link). */
  requestedDraftEntry?: ChatDraftEntry | undefined;
  surfaceActive?: boolean;
  workspaceId?: string | undefined;
} = {}) {
  useEffect(() => {
    if (!import.meta.env.DEV) return undefined;
    traceCommaNav("home-mount");
    return () => {
      traceCommaNav("home-unmount");
    };
  }, []);

  const locale = useCommaLocale();
  const messages = useCommaMessages();
  const registry = useChatRegistry();
  const activeWorkspace = useActiveWorkspace(!workspaceId);
  const effectiveWorkspaceId = workspaceId ?? activeWorkspace?.workspace?.id;
  const workspaceUndetermined =
    !workspaceId &&
    Boolean(activeWorkspace?.selected) &&
    (activeWorkspace?.status !== "ready" || !activeWorkspace.workspace);
  const chat = useWorkspaceChat({ routeWorkspaceId: workspaceId });
  const rememberedTarget = registry.getHomeConversationTarget();
  const retainedConversationTarget = workspaceUndetermined
    ? undefined
    : !effectiveWorkspaceId || rememberedTarget?.workspaceId === effectiveWorkspaceId
      ? rememberedTarget
      : undefined;
  const [pendingDraft, setPendingDraft] = useState("");
  // Where the words waiting for the conversation were written when not here: kept until they are applied or emptied.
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
    // The words leave Home with their source: the next words written here have none.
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
          workspaceId ?? (activeWorkspace?.selected ? effectiveWorkspaceId : undefined);
        const expectedWorkspaceId = workspaceId ?? effectiveWorkspaceId;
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
          // Words a Raycast link handed over go through the conversation's draft, which carries their source to
          // the send.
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

  // The conversation's callbacks keep their identity when Home hides and shows
  // again, so a page switch does not render its composer and menus.
  const sendPendingDraftRef = useRef(sendPendingDraft);
  sendPendingDraftRef.current = sendPendingDraft;
  const handleSend = useCallback(
    (value: string) => sendPendingDraftRef.current(value),
    []
  );
  const handleDraftChange = useCallback((draft: string, entry?: ChatDraftEntry) => {
    setPendingError(undefined);
    setPendingDraft(draft);
    setPendingDraftEntry((before) => (draft.trim() ? (entry ?? before) : undefined));
  }, []);
  const handlePendingDraftApplied = useCallback(() => {
    setPendingDraft("");
    setPendingDraftEntry(undefined);
  }, []);
  const handlePendingErrorClear = useCallback(() => setPendingError(undefined), []);

  const expectedWorkspaceId = workspaceId ?? effectiveWorkspaceId;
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
  const conversationTarget = readyChat
    ? {
        conversationId: readyChat.conversation.id,
        groupId: readyChat.groupId,
        workspaceId: readyChat.workspaceId,
      }
    : chat.state.status === "loading" || chat.state.status === "error"
      ? retainedMatchesWorkspace
      : undefined;
  const conversationSummary = readyChat
    ? readyChat.conversation
    : retainedMatchesWorkspace?.summary;

  return (
    <HomeConversation
      composerDisabled={pendingSend}
      conversationSummary={conversationSummary}
      conversationTarget={conversationTarget}
      onConnectApps={onConnectApps}
      onDraftChange={handleDraftChange}
      onPendingDraftApplied={handlePendingDraftApplied}
      onPendingErrorClear={handlePendingErrorClear}
      onRequestedDraftTaken={onRequestedDraftTaken}
      onRetry={chat.retry}
      onSend={handleSend}
      pendingDraft={pendingDraft}
      pendingDraftEntry={pendingDraftEntry}
      pendingError={pendingError}
      requestedDraft={requestedDraft}
      requestedDraftEntry={requestedDraftEntry}
      surfaceActive={surfaceActive}
      workspaceState={chat.state}
    />
  );
});

// Both render nothing: route-level resolution feedback rides the toast stack
// (persistent, with a Retry action) and clears itself when the state recovers.
function HomeResolutionFeedback({
  onRetry,
  pendingError,
  workspaceState,
}: {
  onRetry: () => unknown;
  pendingError: string | undefined;
  workspaceState: WorkspaceChatState;
}) {
  // Workspace feedback already owns the recovery action. Do not cover it with
  // a second toast for the same failed startup send.
  const sendError =
    workspaceState.status === "loading" || workspaceState.status === "ready"
      ? pendingError
      : undefined;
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
  return <WorkspaceResolutionFeedback onRetry={onRetry} state={workspaceState} />;
}

function WorkspaceResolutionFeedback({
  onRetry,
  state,
}: {
  onRetry: () => unknown;
  state: WorkspaceChatState;
}) {
  const messages = useCommaMessages();
  const status = state.status;
  // The first-launch onboarding covers Home and reports workspace preparation
  // itself. This feedback waits for it to close, then shows what still applies.
  const onboardingOpen = useOnboardingOpen();
  const heldBack = useRef(onboardingOpen);

  useEffect(() => {
    if (onboardingOpen) {
      heldBack.current = true;
      return undefined;
    }
    if (heldBack.current) {
      heldBack.current = false;
      // Home's few automatic retries may have run out under a long
      // onboarding while the workspace was still being prepared: ask again
      // once, so the composer the onboarding hands over can send.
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

function HomeConversation({
  composerDisabled,
  conversationSummary,
  conversationTarget,
  onConnectApps,
  onDraftChange,
  onPendingDraftApplied,
  onPendingErrorClear,
  onRequestedDraftTaken,
  onRetry,
  onSend,
  pendingDraft,
  pendingDraftEntry,
  pendingError,
  requestedDraft,
  requestedDraftEntry,
  surfaceActive,
  workspaceState,
}: {
  composerDisabled: boolean;
  conversationSummary: CommaConversation | undefined;
  conversationTarget:
    | { conversationId: string; groupId: string; workspaceId: string }
    | undefined;
  onConnectApps?: (() => void) | undefined;
  onDraftChange: (draft: string, entry?: ChatDraftEntry) => void;
  onPendingDraftApplied: () => void;
  onPendingErrorClear: () => void;
  onRequestedDraftTaken?: (() => void) | undefined;
  onRetry: () => unknown;
  onSend: (draft: string) => unknown;
  pendingDraft: string;
  pendingDraftEntry?: ChatDraftEntry | undefined;
  pendingError: string | undefined;
  requestedDraft?: string | undefined;
  requestedDraftEntry?: ChatDraftEntry | undefined;
  surfaceActive: boolean;
  workspaceState: WorkspaceChatState;
}) {
  // Greets the signed-in user by name in the briefing title (no auth in
  // isolated renders: stories and tests keep the plain greeting). Accounts
  // without a profile name still get greeted: fall back to the email local
  // part, the same identity the sidebar account row shows.
  const auth = useContext(CommaAuthContext);
  const greetingName = auth
    ? getUserDisplayName({ displayName: auth.userDisplayName, email: auth.userEmail })
    : undefined;
  // A guest Session has only its Router chat: no skills, recommendations, or Tasks.
  const guest = auth?.isGuest === true;
  // The Routines wait for the first-launch onboarding: its apps step starts
  // them once, with every app it connected (useOnboardingRoutines). Read
  // before or under it, they would start before any app is connected and
  // restart with each connection.
  const onboardingAhead = useOnboardingAhead();
  const messages = useCommaMessages();
  const registry = useChatRegistry();
  const conversationId = conversationTarget?.conversationId;
  const groupId = conversationTarget?.groupId;
  const workspaceId = conversationTarget?.workspaceId;
  const conversation = useConversation(workspaceId, groupId, conversationId);
  const skills = useWorkspaceSkills(guest ? "" : (workspaceId ?? ""));
  const { openBrowser, openChat, openMailPreview, openStillfailPreview } =
    useChatSidebarActions();
  // A computer's screen asked for from Settings › Devices opens beside this chat.
  useOpenPendingScreen(
    conversationId && groupId && workspaceId
      ? { conversationId, groupId, workspaceId }
      : undefined
  );
  // The onboarding's "Start chatting" lands on this composer.
  const [composerFocusRequest, setComposerFocusRequest] = useState(0);
  useOnboardingHandoff(() => {
    if (surfaceActive) setComposerFocusRequest((request) => request + 1);
  });
  // Each hand-over from another page is written into the composer once.
  const [composerDraftRequest, setComposerDraftRequest] =
    useState<ComposerDraftRequest>();
  useEffect(() => {
    if (!requestedDraft) return;
    setComposerDraftRequest({
      text: requestedDraft,
      ...(requestedDraftEntry ? { entry: requestedDraftEntry } : {}),
    });
    onRequestedDraftTaken?.();
  }, [onRequestedDraftTaken, requestedDraft, requestedDraftEntry]);

  useLayoutEffect(() => {
    if (!workspaceId || !groupId || !conversationId) return;
    registry.rememberHomeConversationTarget(
      workspaceId,
      groupId,
      conversationId,
      conversationSummary
    );
  }, [conversationId, conversationSummary, groupId, registry, workspaceId]);

  // Home shows its composer before its conversation loads; a Chat Sidebar the
  // reader opens in that window stays open once the conversation arrives.
  useRegisterChatSidebarHost(surfaceActive ? conversationTarget : undefined, {
    awaitingHost: surfaceActive,
    commaCenter: true,
  });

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
      openChat(
        { conversationId, groupId, workspaceId },
        {
          conversationId: conversationRef.conversationId,
          groupId: conversationRef.groupId ?? groupId,
          kind: "agent_task",
          title: conversationRef.title,
          workspaceId,
        }
      );
    },
    [conversationId, groupId, openChat, workspaceId]
  );
  const handleOpenInCommaBrowser = useCallback(
    (url: string) => {
      if (!conversationId || !groupId || !workspaceId) return;
      if (isStillfailChatLink(url)) {
        openStillfailPreview(
          { conversationId, groupId, workspaceId },
          { id: url.trim(), href: url.trim(), workspaceId }
        );
        return;
      }
      if (isMailPreviewLink(url)) {
        openMailPreview(
          { conversationId, groupId, workspaceId },
          { id: url.trim(), href: url.trim(), workspaceId }
        );
        return;
      }
      openBrowser({ conversationId, groupId, workspaceId }, { url });
    },
    [
      conversationId,
      groupId,
      openBrowser,
      openMailPreview,
      openStillfailPreview,
      workspaceId,
    ]
  );
  const handleOpenRecommendationTask = useCallback(
    (targetConversationId: string) => {
      if (!conversationId || !groupId || !workspaceId) return;
      openChat(
        { conversationId, groupId, workspaceId },
        {
          conversationId: targetConversationId,
          groupId,
          kind: "agent_task",
          workspaceId,
        }
      );
    },
    [conversationId, groupId, openChat, workspaceId]
  );
  // A Routine prompt is staged above the focused composer as one tile, with
  // the conversation's other staged snippets.
  const composerDraftSnippets = useConversationDraftSnippets(conversationId);
  const { setItems: setComposerSnippets } = composerDraftSnippets;
  const handleUseRecommendationPrompt = useCallback(
    (prompt: RecommendationComposerPrompt) => {
      onPendingErrorClear();
      // A second press on the same row stages nothing new.
      setComposerSnippets((current) =>
        current.some((snippet) => snippet.text === prompt.text)
          ? current
          : [...current, createChatDraftSnippet({ ...prompt, kind: "routine" })]
      );
      setComposerFocusRequest((request) => request + 1);
    },
    [onPendingErrorClear, setComposerSnippets]
  );

  // Only whether the channel holds a draft matters here, so this surface
  // re-renders when the draft empties or fills, not on each keystroke.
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
    // An ordinary draft is set as it always was, with the text alone.
    if (pendingDraftEntry)
      conversation.channel.setDraft(pendingDraft, pendingDraftEntry);
    else conversation.channel.setDraft(pendingDraft);
    onPendingDraftApplied();
  }, [
    conversation.channel,
    channelHasDraft,
    conversationTarget,
    onPendingDraftApplied,
    pendingDraft,
    pendingDraftEntry,
  ]);

  // Everything handed down besides `state` keeps its identity while the
  // conversation streams: the composer, the rails and the menus below are
  // memoized, and a fresh object per chunk would render them all each time.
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
              onPendingErrorClear();
              return send(text, options);
            },
            setDraft: (draft, entry) => {
              onPendingErrorClear();
              return entry ? setDraft(draft, entry) : setDraft(draft);
            },
          }
        : {
            discard: () => undefined,
            refresh: onRetry,
            removeAttachment: () => undefined,
            retry: () => undefined,
            retryAttachment: () => undefined,
            send: onSend,
            tracksSendAnalytics: true,
            setDraft: onDraftChange,
          },
    [
      answerQuestion,
      attachConversationFiles,
      attachFiles,
      channel,
      discard,
      isBound,
      onDraftChange,
      onPendingErrorClear,
      onRetry,
      onSend,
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
  const state: ConversationViewState = isBound
    ? conversation.state
    : idleConversationChannelState;
  // The pending draft shows until the bound channel takes it over.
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
    (workspaceState.status === "error" ||
      workspaceState.status === "provisioning" ||
      workspaceState.status === "hidden" ||
      workspaceState.status === "unauthorized");
  const composerPlaceholder =
    workspaceState.status === "provisioning"
      ? messages.home_workspace_preparing_placeholder()
      : undefined;
  const composerPresentation = useMemo<ConversationComposerPresentation>(
    () => ({
      disabled: composerDisabled,
      draftRequest: composerDraftRequest,
      focusRequest: composerFocusRequest,
      snippets: composerDraftSnippets,
      feedback: (
        <HomeResolutionFeedback
          onRetry={onRetry}
          pendingError={pendingError}
          workspaceState={workspaceState}
        />
      ),
      ...(composerPlaceholder ? { placeholder: composerPlaceholder } : {}),
      submitDisabled: composerDisabled || workspaceSubmitBlocked,
    }),
    [
      composerDisabled,
      composerDraftRequest,
      composerDraftSnippets,
      composerFocusRequest,
      composerPlaceholder,
      onRetry,
      pendingError,
      workspaceState,
      workspaceSubmitBlocked,
    ]
  );
  const personalRecommendations =
    useWorkspaceCapabilityInScope("personalRecommendations", { workspaceId }) !== false;
  const recommendationsActive =
    surfaceActive && !onboardingAhead && personalRecommendations;
  const recommendationsContent = useMemo(
    () =>
      workspaceId && conversationId && !guest && personalRecommendations ? (
        <RecommendationRail
          active={recommendationsActive}
          greetingName={greetingName}
          onConnectApps={onConnectApps}
          onOpenTask={handleOpenRecommendationTask}
          onOpenUrl={handleOpenInCommaBrowser}
          onUsePrompt={handleUseRecommendationPrompt}
          workspaceId={workspaceId}
        />
      ) : undefined,
    [
      conversationId,
      greetingName,
      guest,
      handleOpenInCommaBrowser,
      handleOpenRecommendationTask,
      handleUseRecommendationPrompt,
      personalRecommendations,
      onConnectApps,
      recommendationsActive,
      workspaceId,
    ]
  );
  // A Task opened from the board opens beside this chat, as its chips in the
  // transcript do; the board and the chat stay in view.
  const handleOpenTaskBeside = useCallback(
    (task: TaskViewModel) => {
      if (!conversationId || !groupId || !workspaceId) return;
      openChat(
        { conversationId, groupId, workspaceId },
        {
          conversationId: task.conversationId,
          groupId: task.groupId,
          kind: "agent_task",
          title: task.title,
          workspaceId: task.workspaceId,
        }
      );
    },
    [conversationId, groupId, openChat, workspaceId]
  );
  const tasksRailLoading =
    workspaceState.status === "hidden" || workspaceState.status === "unauthorized";
  const tasksContent = useMemo(
    () =>
      guest ? undefined : tasksRailLoading ? (
        <HomeTasksRailLoading />
      ) : (
        <HomeTasksRail
          enabled={surfaceActive}
          onOpenBeside={isBound ? handleOpenTaskBeside : undefined}
        />
      ),
    [guest, handleOpenTaskBeside, isBound, surfaceActive, tasksRailLoading]
  );

  return (
    <HomeConversationSurface
      actions={actions}
      composerPresentation={composerPresentation}
      draftSource={draftSource}
      groupId={groupId}
      // A guest has no Tasks or in-app browser; links open normally.
      onOpenConversationRef={guest ? undefined : handleOpenConversationRef}
      onOpenInCommaBrowser={guest ? undefined : handleOpenInCommaBrowser}
      hideRecommendationsRail={!personalRecommendations}
      recommendationsContent={recommendationsContent}
      skills={isBound ? skills : noSkills}
      state={state}
      surfaceActive={surfaceActive}
      tasksContent={tasksContent}
      workspaceId={workspaceId}
    />
  );
}

const noSkills: CommaSkill[] = [];

function HomeConversationSurface({
  actions,
  composerPresentation,
  draftSource,
  groupId,
  hideRecommendationsRail = false,
  onOpenConversationRef,
  onOpenInCommaBrowser,
  recommendationsContent,
  skills,
  state,
  surfaceActive,
  tasksContent,
  workspaceId,
}: {
  actions: ConversationViewActions;
  composerPresentation?: ConversationComposerPresentation | undefined;
  draftSource: ComposerDraftSource;
  groupId?: string | undefined;
  hideRecommendationsRail?: boolean | undefined;
  onOpenConversationRef?: ((conversationRef: ChatConversationRef) => void) | undefined;
  onOpenInCommaBrowser?: ((url: string) => void) | undefined;
  recommendationsContent?: ReactNode;
  skills: CommaSkill[];
  state: ConversationViewState;
  surfaceActive: boolean;
  tasksContent?: ReactNode;
  workspaceId?: string | undefined;
}) {
  const messages = useCommaMessages();
  const greetLabel = messages.home_greet_panel();
  const tasksLabel = messages.tasks_title();
  const leadingPanel = useMemo(
    () =>
      hideRecommendationsRail ? undefined : (
        <>
          <HomeRail id="comma-home-greet-panel" label={greetLabel} name="greet">
            {recommendationsContent}
          </HomeRail>
          <HomeRailCollapseHandle
            controls="comma-home-greet-panel"
            label={greetLabel}
            name="greet"
          />
        </>
      ),
    [greetLabel, hideRecommendationsRail, recommendationsContent]
  );
  const trailingPanel = useMemo(
    () => (
      <>
        <HomeRailCollapseHandle
          controls="comma-home-tasks-panel"
          label={tasksLabel}
          name="tasks"
        />
        <HomeRail id="comma-home-tasks-panel" label={tasksLabel} name="tasks">
          {tasksContent}
        </HomeRail>
      </>
    ),
    [tasksContent, tasksLabel]
  );
  // Without voice labs Home's chat keeps its own layout: no row for the call.
  const callEnabled = useDesktopCallEnabled();
  const homeAccessory = useMemo(
    () => (callEnabled ? <HomeCallControl workspaceId={workspaceId} /> : undefined),
    [callEnabled, workspaceId]
  );

  return (
    <ConversationView
      actions={actions}
      live
      composerPresentation={composerPresentation}
      draftSource={draftSource}
      groupId={groupId}
      leadingPanel={leadingPanel}
      onOpenConversationRef={onOpenConversationRef}
      onOpenInCommaBrowser={onOpenInCommaBrowser}
      skills={skills}
      state={state}
      surfaceActive={surfaceActive}
      trailingPanel={trailingPanel}
      homeAccessory={homeAccessory}
      variant="home"
      workspaceId={workspaceId}
    />
  );
}

export type HomePanelName = "greet" | "tasks";

// A Home rail column; the shared geometry folds it below its 240px floor.
export function HomeRail({
  children,
  id,
  label,
  name,
}: {
  children?: ReactNode;
  id: string;
  label: string;
  name: HomePanelName;
}) {
  const folded = useHomeRailFolded(name);

  return (
    <aside
      aria-label={label}
      className={`comma-home-rail comma-home-${name}-rail`}
      data-folded={folded}
      data-testid={`home-${name}-rail`}
      id={id}
    >
      <div className="comma-home-rail-surface">
        {children ?? (
          <>
            <h2 className="app-sr-only">{label}</h2>
            <div
              className="comma-home-card-stack"
              data-testid={`home-${name}-card-stack`}
            />
          </>
        )}
      </div>
    </aside>
  );
}

export function EmptyRoute({
  ariaLabel,
  icon,
  title,
}: {
  ariaLabel?: string;
  icon: AppIconName;
  title: string;
}) {
  return (
    <section
      className="comma-empty-route flex min-h-0 w-full min-w-0 flex-1 items-center justify-center p-5xl"
      aria-label={ariaLabel ?? title}
    >
      <div
        className="comma-empty-route-marker flex min-w-40 flex-col items-center gap-lg text-secondary"
        data-testid="route-content"
      >
        <AppIcon name={icon} className="comma-empty-route-icon text-tertiary" />
        <h1 className="m-0 text-lg font-medium text-primary">{title}</h1>
      </div>
    </section>
  );
}

function hasDraftText(draft: string) {
  return draft.length > 0;
}
