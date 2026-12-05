import { useOpenPendingScreen } from "./remote-screen/pendingScreen";
import {
  createChatDraftSnippet,
  useConversationDraftSnippets,
} from "./chat/composer/draftSnippets";
import { beginCommaMessageSend } from "../analytics/client";
import { acceptedSendPromise } from "./chat/conversation/sendAcceptance";
import type { RecommendationBriefOption } from "@comma/recommendation-contract";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import {
  createContext,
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
import { useCall, useTopic } from "@comma/core-client";
import { HomeTasksRail, HomeTasksRailLoading } from "./home/HomeTasksRail";
import { HomeFirstPrinciples } from "./home/HomeFirstPrinciples";
import { useHomeDeskEnabled } from "./home/homeDeskPreference";
import { HomeReviewQueue, type HomeReviewFilter } from "./home/HomeReviewQueue";
import {
  buildHomeReviewItems,
  buildReviewExecutePrompt,
  type HomeReviewItem,
} from "./home/homeReviewModels";
import { useWorkspaceTasks, type TaskViewModel } from "./tasks/useWorkspaceTasks";
import { HomeRail } from "./home/HomeRailFolds";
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
  parseRenderableRecommendationCard,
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
    (url: string, options?: { sourceId?: string | undefined }) => {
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
          {
            id: url.trim(),
            href: url.trim(),
            ...(options?.sourceId ? { sourceId: options.sourceId } : {}),
            workspaceId,
          }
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
  // The texts staged now: the Home desk lights a card's chat button by them.
  const stagedPromptTexts = useMemo(
    () => new Set(composerDraftSnippets.items.map((snippet) => snippet.text)),
    [composerDraftSnippets.items]
  );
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
  const homeDeskEnabled = useHomeDeskEnabled();
  const recommendationsActive =
    surfaceActive && !onboardingAhead && personalRecommendations;
  const [reviewQueueFilter, setReviewQueueFilter] = useState<HomeReviewFilter | null>(
    null
  );
  const openReviewQueueAll = useCallback(() => setReviewQueueFilter("all"), []);
  const openReviewQueueTasks = useCallback(() => setReviewQueueFilter("task"), []);
  const closeReviewQueue = useCallback(() => setReviewQueueFilter(null), []);
  const recommendationsContent = useMemo(
    () =>
      workspaceId && conversationId && !guest && personalRecommendations ? (
        <RecommendationRail
          active={recommendationsActive}
          greetingName={greetingName}
          onConnectApps={onConnectApps}
          onOpenReviewQueue={openReviewQueueAll}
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
      openReviewQueueAll,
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
          onReviewNeedsReview={
            isBound && workspaceId ? openReviewQueueTasks : undefined
          }
        />
      ),
    [
      guest,
      handleOpenTaskBeside,
      isBound,
      openReviewQueueTasks,
      surfaceActive,
      tasksRailLoading,
      workspaceId,
    ]
  );

  const handleSendPrompt = useCallback(
    (text: string) => void actions.send(text),
    [actions]
  );

  if (homeDeskEnabled && !guest && reviewQueueFilter === null) {
    return (
      <HomeDeskRouterChatContext.Provider
        value={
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
            surfaceActive={surfaceActive}
            variant="home"
            workspaceId={workspaceId}
          />
        }
      >
        <HomeFirstPrinciplesHost
          onConnectApps={onConnectApps}
          onOpenInCommaBrowser={handleOpenInCommaBrowser}
          onSendPrompt={handleSendPrompt}
          onStagePrompt={handleUseRecommendationPrompt}
          personalRecommendations={personalRecommendations}
          stagedPromptTexts={stagedPromptTexts}
          surfaceActive={surfaceActive}
          workspaceId={workspaceId}
        />
      </HomeDeskRouterChatContext.Provider>
    );
  }

  if (reviewQueueFilter !== null && workspaceId && !guest) {
    return (
      <HomeReviewQueueHost
        greetingName={greetingName}
        initialFilter={reviewQueueFilter}
        onBack={closeReviewQueue}
        onOpenTask={handleOpenTaskBeside}
        onOpenUrl={handleOpenInCommaBrowser}
        onSendPrompt={(text) => void actions.send(text)}
        onStagePrompt={(prompt) => {
          closeReviewQueue();
          handleUseRecommendationPrompt(prompt);
        }}
        personalRecommendations={personalRecommendations}
        workspaceId={workspaceId}
      />
    );
  }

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
  onOpenInCommaBrowser?:
    | ((url: string, options?: { sourceId?: string | undefined }) => void)
    | undefined;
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
      variant="home"
      workspaceId={workspaceId}
    />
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

const EMPTY_TASKS: readonly TaskViewModel[] = [];

/**
 * The workspace's Tasks for a Home surface. Right after a switch the Task list
 * can still be the previous workspace's for a frame or more: those Tasks are
 * not this workspace's, so the surface shows none until the list catches up.
 */
function useHomeWorkspaceTasks(
  workspaceId: string | undefined,
  enabled: boolean
): { activeGroupId: string | undefined; tasks: readonly TaskViewModel[] } {
  const { activeGroupId, result, tasks } = useWorkspaceTasks({
    enabled,
    stationTasks: true,
  });
  const listed = result?.activeWorkspaceId;
  return workspaceId && listed && listed !== workspaceId
    ? { activeGroupId: undefined, tasks: EMPTY_TASKS }
    : { activeGroupId, tasks };
}

function HomeReviewQueueHost({
  greetingName,
  initialFilter,
  onBack,
  onOpenTask,
  onOpenUrl,
  onSendPrompt,
  onStagePrompt,
  personalRecommendations,
  workspaceId,
}: {
  greetingName?: string | undefined;
  initialFilter: HomeReviewFilter;
  onBack: () => void;
  onOpenTask: (task: TaskViewModel) => void;
  onOpenUrl: (url: string, options?: { sourceId?: string | undefined }) => void;
  onSendPrompt: (text: string) => void;
  onStagePrompt: (prompt: RecommendationComposerPrompt) => void;
  personalRecommendations: boolean;
  workspaceId: string;
}) {
  const messages = useCommaMessages();
  const locale = useCommaLocale();
  const call = useCall();
  const timezone = useMemo(() => Intl.DateTimeFormat().resolvedOptions().timeZone, []);
  // A workspace without the personal briefing (a Team one) reads none.
  const shown = useTopic(
    personalRecommendations
      ? {
          topic: "recommendations",
          workspace: workspaceId,
          timezone,
          locale,
        }
      : null
  ).value;
  const { tasks } = useHomeWorkspaceTasks(workspaceId, true);

  const renderableCards = useMemo(
    () =>
      shown?.envelope?.snapshot?.cards?.flatMap((card) => {
        const parsed = parseRenderableRecommendationCard(card);
        return parsed ? [parsed] : [];
      }) ?? [],
    [shown?.envelope?.snapshot?.cards]
  );

  const items = useMemo(
    () =>
      buildHomeReviewItems({
        cards: renderableCards,
        copy: {
          applyChanges: messages.home_review_action_apply_changes(),
          approveTask: messages.home_review_action_approve_task(),
          createAutomation: messages.home_review_action_create_automation(),
          openLink: messages.home_review_action_open_link(),
          postReply: messages.home_review_action_post_reply(),
          sendReply: messages.home_review_action_send_reply(),
          startTask: messages.home_review_action_start_task(),
          taskNeedsReviewReason: messages.home_review_task_reason(),
          taskSourceLabel: messages.home_review_task_source(),
        },
        sources: shown?.envelope?.settings.sources ?? [],
        tasks,
      }),
    [messages, renderableCards, shown?.envelope?.settings.sources, tasks]
  );

  const isZh = locale.toLowerCase().startsWith("zh");

  const handleExecute = useCallback(
    async (item: HomeReviewItem, editedText?: string) => {
      if (item.primaryAction.kind === "open_url") {
        onOpenUrl(
          item.primaryAction.href,
          item.primaryAction.sourceId
            ? { sourceId: item.primaryAction.sourceId }
            : undefined
        );
        return;
      }
      if (item.primaryAction.kind === "approve_task" && item.task) {
        try {
          await call("tasks.accept", {
            conversation: item.task.conversationId,
            group: item.task.groupId,
            reviewVersion: item.task.archiveVersion ?? item.task.updatedAt,
          });
        } catch {
          onOpenTask(item.task);
        }
        return;
      }
      onSendPrompt(buildReviewExecutePrompt(item, { editedText, isZh }));
      if (item.dismissSource && workspaceId) {
        void call("recommendations.dismiss", {
          workspace: workspaceId,
          ...item.dismissSource,
          reason: "handled",
        }).catch(() => undefined);
      }
    },
    [call, isZh, onOpenTask, onOpenUrl, onSendPrompt, workspaceId]
  );

  const handleDiscuss = useCallback(
    (item: HomeReviewItem, editedText?: string) => {
      if (item.task) {
        onBack();
        onOpenTask(item.task);
        return;
      }
      onStagePrompt({
        source: item.source,
        sourceUrl: item.sourceUrl,
        text:
          editedText && editedText.trim().length > 0
            ? editedText.trim()
            : item.discussPrompt,
      });
    },
    [onBack, onOpenTask, onStagePrompt]
  );

  const handleOpenSource = useCallback(
    (item: HomeReviewItem) => {
      if (item.task) {
        onBack();
        onOpenTask(item.task);
        return;
      }
      if (item.sourceUrl) {
        onOpenUrl(
          item.sourceUrl,
          item.sourceId ? { sourceId: item.sourceId } : undefined
        );
      }
    },
    [onBack, onOpenTask, onOpenUrl]
  );

  const handleDismiss = useCallback(
    async (item: HomeReviewItem) => {
      if (!item.dismissSource) return true;
      try {
        await call("recommendations.dismiss", {
          workspace: workspaceId,
          ...item.dismissSource,
        });
        return true;
      } catch {
        return false;
      }
    },
    [call, workspaceId]
  );

  return (
    <HomeReviewQueue
      // Settled, snoozed and edited items belong to this workspace.
      key={workspaceId}
      greetingName={greetingName}
      initialFilter={initialFilter}
      items={items}
      onBack={onBack}
      onDiscuss={handleDiscuss}
      onDismiss={handleDismiss}
      onExecute={handleExecute}
      onOpenSource={handleOpenSource}
      onOpenUrl={onOpenUrl}
      workspaceId={workspaceId}
    />
  );
}

const HomeDeskRouterChatContext = createContext<ReactNode>(null);

function HomeDeskRouterChatOutlet() {
  return useContext(HomeDeskRouterChatContext);
}

const HomeFirstPrinciplesHost = memo(function HomeFirstPrinciplesHost({
  onConnectApps,
  onOpenInCommaBrowser,
  onSendPrompt,
  onStagePrompt,
  personalRecommendations,
  surfaceActive,
  workspaceId,
  stagedPromptTexts,
}: {
  onConnectApps?: (() => void) | undefined;
  onOpenInCommaBrowser?:
    | ((url: string, options?: { sourceId?: string | undefined }) => void)
    | undefined;
  onSendPrompt: (text: string) => void;
  onStagePrompt: (prompt: RecommendationComposerPrompt) => void;
  personalRecommendations: boolean;
  /** The texts staged in the composer now. */
  stagedPromptTexts?: ReadonlySet<string> | undefined;
  surfaceActive: boolean;
  workspaceId?: string | undefined;
}) {
  const messages = useCommaMessages();
  const locale = useCommaLocale();
  const call = useCall();
  const timezone = useMemo(() => Intl.DateTimeFormat().resolvedOptions().timeZone, []);
  const shown = useTopic(
    personalRecommendations && workspaceId
      ? {
          topic: "recommendations",
          workspace: workspaceId,
          timezone,
          locale,
        }
      : null
  ).value;

  const renderableCards = useMemo(
    () =>
      shown?.envelope?.snapshot?.cards?.flatMap((card) => {
        const parsed = parseRenderableRecommendationCard(card);
        return parsed ? [parsed] : [];
      }) ?? [],
    [shown?.envelope?.snapshot?.cards]
  );

  // Needs-review Tasks live in Router Chat's dock bar above the composer;
  // Home's right-hand deck carries external recommendation items only.
  const items = useMemo(
    () =>
      buildHomeReviewItems({
        cards: renderableCards,
        copy: {
          applyChanges: messages.home_review_action_apply_changes(),
          approveTask: messages.home_review_action_approve_task(),
          createAutomation: messages.home_review_action_create_automation(),
          openLink: messages.home_review_action_open_link(),
          postReply: messages.home_review_action_post_reply(),
          sendReply: messages.home_review_action_send_reply(),
          startTask: messages.home_review_action_start_task(),
          taskNeedsReviewReason: messages.home_review_task_reason(),
          taskSourceLabel: messages.home_review_task_source(),
        },
        sources: shown?.envelope?.settings.sources ?? [],
        tasks: EMPTY_TASKS,
      }),
    [messages, renderableCards, shown?.envelope?.settings.sources]
  );

  const isZh = locale.toLowerCase().startsWith("zh");

  const handleExecute = useCallback(
    async (
      item: HomeReviewItem,
      editedText?: string,
      selectedOption?: RecommendationBriefOption
    ) => {
      if (item.primaryAction.kind === "open_url") {
        onOpenInCommaBrowser?.(
          item.primaryAction.href,
          item.primaryAction.sourceId
            ? { sourceId: item.primaryAction.sourceId }
            : undefined
        );
        return;
      }
      onSendPrompt(
        buildReviewExecutePrompt(item, { editedText, isZh, selectedOption })
      );
      if (item.dismissSource && workspaceId) {
        void call("recommendations.dismiss", {
          workspace: workspaceId,
          ...item.dismissSource,
          reason: "handled",
        }).catch(() => undefined);
      }
    },
    [call, isZh, onOpenInCommaBrowser, onSendPrompt, workspaceId]
  );

  const handleDiscuss = useCallback(
    (
      item: HomeReviewItem,
      editedText?: string,
      selectedOption?: RecommendationBriefOption
    ) => {
      const stagedText = item.brief
        ? buildReviewExecutePrompt(item, { editedText, isZh, selectedOption })
        : editedText && editedText.trim().length > 0
          ? editedText.trim()
          : item.discussPrompt;
      onStagePrompt({
        source: item.source,
        sourceUrl: item.sourceUrl,
        text: stagedText,
      });
    },
    [isZh, onStagePrompt]
  );

  const handleOpenSource = useCallback(
    (item: HomeReviewItem) => {
      if (item.sourceUrl) {
        onOpenInCommaBrowser?.(
          item.sourceUrl,
          item.sourceId ? { sourceId: item.sourceId } : undefined
        );
      }
    },
    [onOpenInCommaBrowser]
  );

  const handleDismiss = useCallback(
    async (item: HomeReviewItem) => {
      if (!item.dismissSource || !workspaceId) return true;
      try {
        await call("recommendations.dismiss", {
          workspace: workspaceId,
          ...item.dismissSource,
        });
        return true;
      } catch {
        return false;
      }
    },
    [call, workspaceId]
  );

  // The briefing's manual refresh, as the Routines rail asks for it
  // (RecommendationRail): a refusal by the hourly budget is said in a toast.
  const isRefreshingBriefing =
    (shown?.refreshing ?? false) ||
    (shown?.envelope?.state === "refreshing" && !shown?.failure);
  const refreshBriefingDisabled =
    shown?.envelope?.settings.sources.some((source) => source.enabled) !== true &&
    shown?.failure !== "unavailable";
  const handleRefreshBriefing = useCallback(async () => {
    if (!workspaceId || isRefreshingBriefing) return;
    try {
      const result = await call("recommendations.refresh", { workspace: workspaceId });
      if (result.rateLimited)
        toast.error(messages.recommendations_title(), {
          id: `routine-refresh-refused:${workspaceId}`,
          description: messages.recommendations_rate_limited(),
          testId: "routine-problem-toast",
        });
    } catch {
      // The core says it failed (`failure`); the refresh stays the way back.
    }
  }, [call, isRefreshingBriefing, messages, workspaceId]);
  const onRefreshBriefing = useCallback(
    () => void handleRefreshBriefing(),
    [handleRefreshBriefing]
  );
  // With no snapshot yet, the deck says what the briefing waits for, as the
  // Routines rail does (RecommendationsNoBriefing).
  const briefingEnvelope = shown?.envelope ?? undefined;
  const briefingDiscovering = shown?.discovering ?? false;
  const briefing = useMemo(
    () => ({ discovering: briefingDiscovering, envelope: briefingEnvelope }),
    [briefingDiscovering, briefingEnvelope]
  );

  const renderRouterChat = useCallback(() => <HomeDeskRouterChatOutlet />, []);

  return (
    <HomeFirstPrinciples
      items={items}
      onDiscuss={handleDiscuss}
      onDismiss={handleDismiss}
      onExecute={handleExecute}
      onOpenSource={handleOpenSource}
      onOpenUrl={onOpenInCommaBrowser}
      {...(personalRecommendations
        ? {
            // Before the workspace is known the briefing is not read yet:
            // the deck waits blank instead of saying it is cleared.
            briefing,
            onConnectApps,
            ...(workspaceId
              ? { isRefreshingBriefing, onRefreshBriefing, refreshBriefingDisabled }
              : {}),
          }
        : {})}
      renderRouterChat={renderRouterChat}
      surfaceActive={surfaceActive}
      workspaceId={workspaceId ?? ""}
      stagedPromptTexts={stagedPromptTexts}
    />
  );
});
