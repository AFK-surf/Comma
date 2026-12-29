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
import { getWorkspaceCapabilities } from "@comma/core/contract";
import { useCall, useTopic, type Collaboration } from "@comma/core-client";
import { useNavigate } from "@tanstack/react-router";
import { openTaskTarget } from "./tasks/openTaskTarget";
import { HomeDesk } from "./home/HomeDesk";
import { HomeFirstPrinciples } from "./home/HomeFirstPrinciples";
import { mergeHomePeople } from "./home/meetingFaces";
import type { HomeWidgetRecord } from "./home/spaces/homeLayoutModel";
import {
  HomeTaskWidgetAnswers,
  HomeWidgetAnswers,
} from "./home/spaces/HomeWidgetAnswers";
import type { SendToComma } from "./home/spaces/widgetRequest";
import type { ChatSendOptions } from "./chat/channel/ChatChannel";
import { useHomeSpacesEnabled } from "./homeSpacesFlag";
import { HomeRouterThreadProvider } from "./router-threads/routerThreadHost";
import { HomeThreadDeepLink } from "./router-threads/HomeThreadDeepLink";
import { useUpcomingMeetings } from "./meetings/useUpcomingMeetings";
import {
  buildHomeReviewItems,
  buildReviewExecutePrompt,
  type HomeReviewItem,
} from "./home/homeReviewModels";
import { useWorkspaceTasks, type TaskViewModel } from "./tasks/useWorkspaceTasks";
import { HomeTaskReviewPreview } from "./home/HomeTaskReviewPreview";
import { HomeRailFoldProvider, type CommaHomeRailState } from "./home/HomeRailFolds";
import { commaHomeRailFoldsOpen } from "./shellGeometry";
import { AppIcon, type AppIconName } from "./icons";
import {
  chatSidebarHostKey,
  peopleSidebarHost,
  useChatSidebarActions,
  useOptionalChatSidebarActions,
  useRegisterChatSidebarHost,
} from "./chat-sidebar/ChatSidebarContext";
import {
  isMailPreviewLink,
  isStillfailChatLink,
  parseSystemFileLink,
} from "./links/useLinkPreview";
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
  type ConversationViewState,
} from "./chat/composer/conversationDraft";
import { isStaleChatSessionError, useChatRegistry } from "./chat/ChatProvider";
import {
  useActiveWorkspace,
  usePeopleEnabled,
  useWorkspaceCapabilityInScope,
  useWorkspacePreference,
  useWorkspaces,
} from "./activeWorkspace";
import {
  resolveWorkspaceChat,
  useWorkspaceChat,
  type WorkspaceChatState,
} from "./chat/useWorkspaceChat";
import { useConversation } from "./chat/conversation/useConversation";
import { useWorkspaceSkills } from "./chat/useWorkspaceSkills";
import { CommaAuthContext } from "./auth-context";
import { showOutOfCreditsToast } from "./billing/outOfCredits";
import { useOnboardingHandoff } from "./onboarding/onboardingHandoff";
import { useOnboardingOpen } from "./onboarding/onboardingPresence";
import { useOnboardingAhead } from "./onboarding/useOnboardingAhead";
import { getUserDisplayName } from "./UserAvatar";
import { useHomeRouterFocusRequest } from "./router-floating/RouterChatFloatingContext";
import { useSyncRouterCreatedTasks } from "./router-floating/useSyncRouterCreatedTasks";
import {
  parseRenderableRecommendationCard,
  type RecommendationComposerPrompt,
} from "./recommendations/briefingShared";

// Rail geometry updates do not change the conversation or its data sources.
export const HomeRoute = memo(function HomeRoute({
  onConnectApps,
  onRequestedDraftTaken,
  requestedDraft,
  surfaceActive = true,
  workspaceId,
}: {
  onConnectApps?: (() => void) | undefined;
  /** Called once Home has taken `requestedDraft` into its composer. */
  onRequestedDraftTaken?: (() => void) | undefined;
  /** Text another page hands to the composer, such as a skill's "Try in Chat". */
  requestedDraft?: string | undefined;
  surfaceActive?: boolean;
  workspaceId?: string | undefined;
} = {}) {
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

  const sendPendingDraft = async (value: string, options?: ChatSendOptions) => {
    const text = value.trim();
    // Who sends under an id of their own is not the composer: its draft stays,
    // and they are told when nothing went.
    const own = options?.clientRequestId !== undefined;
    if (own && workspaceBusy) throw new Error(noWorkspaceMessage);
    if (!text || workspaceBusy || (pendingSend && !own)) return;

    if (!own) {
      setPendingSend(true);
      setPendingError(undefined);
      setPendingDraft("");
    }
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
          resolution.conversation.id,
          { routerChat: true }
        );
        const pendingIds = new Set(
          lease.channel.getSnapshot().pending.map((pending) => pending.clientRequestId)
        );
        try {
          boundary = "dispatch";
          const send = lease.channel.send(
            text,
            ...(own ? [{ ...options, consumeDraft: false }] : [])
          );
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
      if (own) {
        if (!sendAccepted) throw error;
      } else if (
        attempt.isCurrent() &&
        !sendAccepted &&
        !isStaleChatSessionError(error)
      ) {
        setPendingDraft(text);
        setPendingError(
          error instanceof Error && error.message === noWorkspaceMessage
            ? noWorkspaceMessage
            : messages.chat_unavailable()
        );
      }
    } finally {
      const updateCurrentRoute = attempt.isCurrent();
      attempt.release();
      if (updateCurrentRoute && !own) setPendingSend(false);
    }
  };

  // The conversation's callbacks keep their identity when Home hides and shows
  // again, so a page switch does not render its composer and menus.
  const sendPendingDraftRef = useRef(sendPendingDraft);
  sendPendingDraftRef.current = sendPendingDraft;
  const handleSend = useCallback(
    (value: string, options?: ChatSendOptions) =>
      sendPendingDraftRef.current(value, options),
    []
  );
  const handleDraftChange = useCallback((draft: string) => {
    setPendingError(undefined);
    setPendingDraft(draft);
  }, []);
  const handlePendingDraftApplied = useCallback(() => {
    setPendingDraft("");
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
  // What Home Spaces keep (widgets, the briefing beside them) belongs to the
  // workspace, and is there before its chat is. Unknown until the workspace is.
  const homeSpaces = useHomeSpacesEnabled();
  const homeWorkspaceId = !homeSpaces
    ? conversationTarget?.workspaceId
    : workspaceUndetermined
      ? undefined
      : (expectedWorkspaceId ?? conversationTarget?.workspaceId);

  return (
    <HomeConversation
      composerDisabled={pendingSend}
      conversationSummary={conversationSummary}
      conversationTarget={conversationTarget}
      homeWorkspaceId={homeWorkspaceId}
      onConnectApps={onConnectApps}
      onDraftChange={handleDraftChange}
      onPendingDraftApplied={handlePendingDraftApplied}
      onPendingErrorClear={handlePendingErrorClear}
      onRequestedDraftTaken={onRequestedDraftTaken}
      onRetry={chat.retry}
      onSend={handleSend}
      pendingDraft={pendingDraft}
      pendingError={pendingError}
      requestedDraft={requestedDraft}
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
  homeWorkspaceId,
  onConnectApps,
  onDraftChange,
  onPendingDraftApplied,
  onPendingErrorClear,
  onRequestedDraftTaken,
  onRetry,
  onSend,
  pendingDraft,
  pendingError,
  requestedDraft,
  surfaceActive,
  workspaceState,
}: {
  composerDisabled: boolean;
  conversationSummary: CommaConversation | undefined;
  conversationTarget:
    | { conversationId: string; groupId: string; workspaceId: string }
    | undefined;
  /** The workspace Home is of, known before its chat is there. */
  homeWorkspaceId: string | undefined;
  onConnectApps?: (() => void) | undefined;
  onDraftChange: (draft: string) => void;
  onPendingDraftApplied: () => void;
  onPendingErrorClear: () => void;
  onRequestedDraftTaken?: (() => void) | undefined;
  onRetry: () => unknown;
  onSend: (draft: string, options?: ChatSendOptions) => unknown;
  pendingDraft: string;
  pendingError: string | undefined;
  requestedDraft?: string | undefined;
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
  const messages = useCommaMessages();
  const registry = useChatRegistry();
  const conversationId = conversationTarget?.conversationId;
  const groupId = conversationTarget?.groupId;
  const workspaceId = conversationTarget?.workspaceId;
  const conversation = useConversation(workspaceId, groupId, conversationId, {
    routerChat: true,
  });
  useSyncRouterCreatedTasks({
    conversationId,
    messages: conversation.state.messages,
    status: conversation.state.status,
    workspaceId,
  });
  const skills = useWorkspaceSkills(guest ? "" : (workspaceId ?? ""));
  const {
    openBrowser,
    openChat,
    openDrivePreview,
    openMailPreview,
    openStillfailPreview,
    openWidgetPage,
  } = useChatSidebarActions();
  // A computer's screen asked for from Settings › Devices opens beside this chat.
  useOpenPendingScreen(
    conversationId && groupId && workspaceId
      ? { conversationId, groupId, workspaceId }
      : undefined
  );
  // The onboarding's "Start chatting" and shell Router shortcuts (⌘J / notification click) land on this composer.
  const [composerFocusRequest, setComposerFocusRequest] = useState(0);
  const homeRouterFocusRequest = useHomeRouterFocusRequest();
  const lastHomeRouterFocusRef = useRef(homeRouterFocusRequest);
  useEffect(() => {
    if (homeRouterFocusRequest === lastHomeRouterFocusRef.current) return;
    lastHomeRouterFocusRef.current = homeRouterFocusRequest;
    if (surfaceActive) setComposerFocusRequest((request) => request + 1);
  }, [homeRouterFocusRequest, surfaceActive]);
  useOnboardingHandoff(() => {
    if (surfaceActive) setComposerFocusRequest((request) => request + 1);
  });
  // Each hand-over from another page is written into the composer once.
  const [composerDraftRequest, setComposerDraftRequest] =
    useState<ComposerDraftRequest>();
  useEffect(() => {
    if (!requestedDraft) return;
    setComposerDraftRequest({ text: requestedDraft });
    onRequestedDraftTaken?.();
  }, [onRequestedDraftTaken, requestedDraft]);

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
  // A Task card's Reply opens its Task beside Home, the way an inline Task in the chat does: Home stays where it is.
  const handlePreviewTask = useCallback(
    (task: TaskViewModel) => {
      if (!conversationId || !groupId || !workspaceId) return false;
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
      return true;
    },
    [conversationId, groupId, openChat, workspaceId]
  );
  const handleOpenInCommaBrowser = useCallback(
    (url: string, options?: { sourceId?: string | undefined }) => {
      if (!conversationId || !groupId || !workspaceId) return;
      const systemFile = parseSystemFileLink(url);
      if (systemFile) {
        openDrivePreview(
          { conversationId, groupId, workspaceId },
          { id: systemFile.driveFileId, name: systemFile.name }
        );
        return;
      }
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
      openDrivePreview,
      openMailPreview,
      openStillfailPreview,
      workspaceId,
    ]
  );
  const handleOpenWidget = useMemo(
    () =>
      conversationId && groupId && workspaceId
        ? (widget: HomeWidgetRecord) =>
            openWidgetPage(
              { conversationId, groupId, workspaceId },
              { id: widget.id, widget, workspaceId }
            )
        : undefined,
    [conversationId, groupId, openWidgetPage, workspaceId]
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
    conversation.channel.setDraft(pendingDraft);
    onPendingDraftApplied();
  }, [
    conversation.channel,
    channelHasDraft,
    conversationTarget,
    onPendingDraftApplied,
    pendingDraft,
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
            setDraft: (draft) => {
              onPendingErrorClear();
              return setDraft(draft);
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
  const homeSpaces = useHomeSpacesEnabled();
  const personalRecommendations =
    useWorkspaceCapabilityInScope("personalRecommendations", {
      workspaceId: homeWorkspaceId,
    }) !== false;

  const handleSendPrompt = useCallback<SendToComma>(
    (text, options) =>
      actions.send(text, options && { ...options, consumeDraft: false }),
    [actions]
  );

  if (!guest) {
    return (
      <HomeRouterThreadProvider target={conversationTarget}>
        <HomeThreadDeepLink active={surfaceActive} />
        {homeSpaces ? (
          <>
            <HomeWidgetAnswers
              groupId={groupId}
              state={state}
              workspaceId={homeWorkspaceId}
            />
            <HomeTaskWidgetAnswers workspaceId={homeWorkspaceId} />
          </>
        ) : null}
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
              homeWorkspaceId={homeWorkspaceId}
              variant="home"
              workspaceId={workspaceId}
            />
          }
        >
          <HomeFirstPrinciplesHost
            greetingName={greetingName}
            onPreviewTask={handlePreviewTask}
            onConnectApps={onConnectApps}
            onOpenInCommaBrowser={handleOpenInCommaBrowser}
            onOpenWidget={handleOpenWidget}
            onSendPrompt={handleSendPrompt}
            onStagePrompt={handleUseRecommendationPrompt}
            personalRecommendations={personalRecommendations}
            stagedPromptTexts={stagedPromptTexts}
            surfaceActive={surfaceActive}
            workspaceId={homeWorkspaceId}
          />
        </HomeDeskRouterChatContext.Provider>
      </HomeRouterThreadProvider>
    );
  }

  return (
    <HomeRailFoldProvider state={guestHomeRailState}>
      <ConversationView
        actions={actions}
        live
        composerPresentation={composerPresentation}
        draftSource={draftSource}
        groupId={groupId}
        skills={noSkills}
        state={state}
        surfaceActive={surfaceActive}
        variant="home"
        workspaceId={workspaceId}
      />
    </HomeRailFoldProvider>
  );
}

const noSkills: CommaSkill[] = [];

const guestHomeRailState: CommaHomeRailState = {
  collapsed: commaHomeRailFoldsOpen,
  folds: { greet: true, tasks: true },
  toggleCollapsed: () => {},
};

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

const HomeDeskRouterChatContext = createContext<ReactNode>(null);

function HomeDeskRouterChatOutlet() {
  return useContext(HomeDeskRouterChatContext);
}

const HomeFirstPrinciplesHost = memo(function HomeFirstPrinciplesHost({
  greetingName,
  onPreviewTask,
  onConnectApps,
  onOpenInCommaBrowser,
  onOpenWidget,
  onSendPrompt,
  onStagePrompt,
  personalRecommendations,
  surfaceActive,
  workspaceId,
  stagedPromptTexts,
}: {
  greetingName?: string | undefined;
  /** Opens a Task beside Home; false when Home has no conversation to open it from. */
  onPreviewTask?: ((task: TaskViewModel) => boolean) | undefined;
  onConnectApps?: (() => void) | undefined;
  onOpenInCommaBrowser?:
    | ((url: string, options?: { sourceId?: string | undefined }) => void)
    | undefined;
  onOpenWidget?: ((widget: HomeWidgetRecord) => void) | undefined;
  onSendPrompt: SendToComma;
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
  const navigate = useNavigate();
  const sidebar = useOptionalChatSidebarActions();
  // The Routines wait for the first-launch onboarding: its apps step starts
  // them once, with every app it connected (useOnboardingRoutines). Read
  // before or under it, they would start before any app is connected and
  // restart with each connection.
  const homeSpaces = useHomeSpacesEnabled();
  const Home = homeSpaces ? HomeDesk : HomeFirstPrinciples;
  const onboardingAhead = useOnboardingAhead();
  const timezone = useMemo(() => Intl.DateTimeFormat().resolvedOptions().timeZone, []);
  const shown = useTopic(
    personalRecommendations && workspaceId && !onboardingAhead
      ? {
          topic: "recommendations",
          workspace: workspaceId,
          timezone,
          locale,
        }
      : null
  ).value;
  const isTeamWorkspace =
    useWorkspaceCapabilityInScope("orgSettings", { workspaceId }) === true;
  const auth = useContext(CommaAuthContext);
  const peopleEnabled = usePeopleEnabled(surfaceActive);
  const workspacePreference = useWorkspacePreference(surfaceActive);
  const briefingActive =
    surfaceActive &&
    personalRecommendations &&
    Boolean(workspaceId) &&
    !onboardingAhead;
  const workspacesValue = useWorkspaces(surfaceActive);
  const teamColleaguesWorkspaceId = isTeamWorkspace
    ? workspaceId
    : workspacesValue?.workspaces.find((workspace) =>
        getWorkspaceCapabilities(workspace).has("orgSettings")
      )?.id;
  const collaborationsValue = useTopic(
    surfaceActive && peopleEnabled ? { topic: "collaborations" } : null
  ).value;
  const peopleContacts = useTopic(
    surfaceActive && workspacePreference !== undefined
      ? { topic: "taskRequests", prefer: workspacePreference }
      : null
  ).value?.people;
  const teamColleagues = useTopic(
    surfaceActive && teamColleaguesWorkspaceId
      ? { topic: "teamColleagues", workspace: teamColleaguesWorkspaceId }
      : null
  ).value?.colleagues;
  const homePeople = useMemo(
    () =>
      mergeHomePeople(peopleContacts, teamColleagues, {
        id: auth?.userId,
        name: auth?.userDisplayName,
        email: auth?.userEmail,
        avatarRevision: auth?.avatarRevision,
      }),
    [
      auth?.avatarRevision,
      auth?.userDisplayName,
      auth?.userEmail,
      auth?.userId,
      peopleContacts,
      teamColleagues,
    ]
  );
  // Reuses the shell's live `tasks` projection so Home's left daily to-do
  // list (and Team Decision Desk) stays in real-time sync when Router creates
  // or updates Tasks.
  const { result: workspaceTasksResult, tasks: rawWorkspaceTasks } = useWorkspaceTasks({
    enabled: surfaceActive,
  });
  const workspaceReady = workspacesValue?.status === "ready";
  const messagesRef = useRef(messages);
  messagesRef.current = messages;
  const creditNoticeWorkspaceRef = useRef<string | null>(null);
  const briefingEnvelopeForNotice = shown?.envelope;
  useEffect(() => {
    if (
      !briefingActive ||
      !workspaceId ||
      !briefingEnvelopeForNotice ||
      !workspaceReady
    )
      return;
    if (
      (briefingEnvelopeForNotice.state === "error" ||
        briefingEnvelopeForNotice.state === "stale") &&
      briefingEnvelopeForNotice.lastError === "insufficient_credits"
    ) {
      if (creditNoticeWorkspaceRef.current !== workspaceId) {
        creditNoticeWorkspaceRef.current = workspaceId;
        showOutOfCreditsToast(
          locale,
          undefined,
          isTeamWorkspace
            ? { isTeamWorkspace: true }
            : {
                title: messagesRef.current.recommendations_out_of_credits_title(),
                description:
                  messagesRef.current.recommendations_out_of_credits_detail(),
              }
        );
      }
    } else {
      creditNoticeWorkspaceRef.current = null;
    }
  }, [
    briefingActive,
    briefingEnvelopeForNotice,
    isTeamWorkspace,
    locale,
    workspaceId,
    workspaceReady,
  ]);
  // Coming back to the window reads the briefing again when it is a minute old.
  useEffect(() => {
    if (!briefingActive) return undefined;
    const revisit = () => {
      if (document.visibilityState === "visible")
        void call("recommendations.revisit", {}).catch(() => undefined);
    };
    document.addEventListener("visibilitychange", revisit);
    window.addEventListener("focus", revisit);
    return () => {
      document.removeEventListener("visibilitychange", revisit);
      window.removeEventListener("focus", revisit);
    };
  }, [briefingActive, call]);
  const homeTasks = useMemo(() => {
    const listed = workspaceTasksResult?.activeWorkspaceId;
    return workspaceId && listed && listed !== workspaceId
      ? EMPTY_TASKS
      : rawWorkspaceTasks;
  }, [rawWorkspaceTasks, workspaceId, workspaceTasksResult?.activeWorkspaceId]);
  const handleOpenTaskPage = useCallback(
    (task: TaskViewModel) => {
      void navigate(openTaskTarget(task));
    },
    [navigate]
  );
  const handlePreviewTask = useCallback(
    (task: TaskViewModel) => {
      if (!onPreviewTask?.(task)) handleOpenTaskPage(task);
    },
    [handleOpenTaskPage, onPreviewTask]
  );
  const handleOpenCollaboration = useCallback(
    (collaboration: Collaboration) => {
      if (collaboration.status === "invited") {
        void navigate({ to: "/inbox" });
        return;
      }
      void navigate(
        openTaskTarget({
          conversationId: collaboration.task.id,
          groupId: collaboration.task.group_id,
          workspaceId: workspaceId || collaboration.task.workspace_id,
        })
      );
    },
    [navigate, workspaceId]
  );
  const handleCloseCollaboration = useCallback(
    async (task: TaskViewModel) => {
      if (!task.archiveVersion) return false;
      try {
        const changed = await call("tasks.setStatus", {
          group: task.groupId,
          conversation: task.conversationId,
          status: "cancelled",
          version: task.archiveVersion,
        });
        if (!changed) return true;
        toast.success(messages.people_collab_closed_toast());
        const sidebarWorkspaceId = workspacePreference || workspaceId;
        if (sidebar && sidebarWorkspaceId) {
          sidebar.closeChat(
            peopleSidebarHost(sidebarWorkspaceId),
            chatSidebarHostKey({
              conversationId: task.conversationId,
              groupId: task.groupId,
              workspaceId: sidebarWorkspaceId,
            })
          );
        }
        return true;
      } catch {
        toast.error(messages.task_requests_failed());
        return false;
      }
    },
    [call, messages, sidebar, workspaceId, workspacePreference]
  );

  const handleLeaveCollaboration = useCallback(
    async (collaboration: Collaboration) => {
      try {
        await call("collaborations.answer", {
          id: collaboration.id,
          answer: "leave",
        });
        toast.success(messages.people_member_left_toast());
        const sidebarWorkspaceId = workspacePreference || workspaceId;
        if (sidebar && sidebarWorkspaceId) {
          sidebar.closeChat(
            peopleSidebarHost(sidebarWorkspaceId),
            chatSidebarHostKey({
              conversationId: collaboration.task.id,
              groupId: collaboration.task.group_id,
              workspaceId: sidebarWorkspaceId,
            })
          );
        }
        return true;
      } catch {
        toast.error(messages.task_requests_failed());
        return false;
      }
    },
    [call, messages, sidebar, workspaceId, workspacePreference]
  );

  const renderableCards = useMemo(
    () =>
      shown?.envelope?.snapshot?.cards?.flatMap((card) => {
        const parsed = parseRenderableRecommendationCard(card);
        return parsed ? [parsed] : [];
      }) ?? [],
    [shown?.envelope?.snapshot?.cards]
  );

  // Personal workspaces show external briefing recommendations on the right
  // deck (while needs-review Tasks sit in Router's dock bar and left reminders).
  // Team workspaces show both briefing recommendations and needs-review Team
  // Tasks on the Decision Desk for one-click approval or discussion.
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
        tasks: isTeamWorkspace ? homeTasks : EMPTY_TASKS,
      }),
    [
      homeTasks,
      isTeamWorkspace,
      messages,
      renderableCards,
      shown?.envelope?.settings.sources,
    ]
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
      if (item.primaryAction.kind === "approve_task" && item.task) {
        try {
          await call("tasks.accept", {
            conversation: item.task.conversationId,
            group: item.task.groupId,
            reviewVersion: item.task.archiveVersion ?? item.task.updatedAt,
          });
        } catch {
          handleOpenTaskPage(item.task);
        }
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
    [call, handleOpenTaskPage, isZh, onOpenInCommaBrowser, onSendPrompt, workspaceId]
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
      if (item.task) {
        handleOpenTaskPage(item.task);
        return;
      }
      if (item.sourceUrl) {
        onOpenInCommaBrowser?.(
          item.sourceUrl,
          item.sourceId ? { sourceId: item.sourceId } : undefined
        );
      }
    },
    [handleOpenTaskPage, onOpenInCommaBrowser]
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
        toast.error(messages.recommendations_title(), {
          id: `routine-dismiss-failed:${workspaceId}`,
          description: messages.recommendations_dismiss_failed(),
          testId: "routine-problem-toast",
        });
        return false;
      }
    },
    [call, messages, workspaceId]
  );

  // Manual briefing refresh: a refusal by the hourly budget is said in a toast.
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
  const upcomingMeetings = useUpcomingMeetings({
    enabled: personalRecommendations && Boolean(workspaceId),
    workspaceId: workspaceId ?? undefined,
  });

  const renderRouterChat = useCallback(() => <HomeDeskRouterChatOutlet />, []);
  // A Task waiting for review is decided on what its Worker wrote: its card reads it.
  const renderTaskPreview = useCallback(
    ({
      active,
      eager,
      openDetail,
      task,
    }: {
      active: boolean;
      eager: boolean;
      openDetail: () => void;
      task: TaskViewModel;
    }) => (
      <HomeTaskReviewPreview
        eager={eager}
        enabled={active}
        onOpenDetail={openDetail}
        task={task}
      />
    ),
    []
  );

  return (
    <Home
      collaborations={collaborationsValue?.items ?? undefined}
      currentUserId={auth?.userId ?? undefined}
      greetingName={greetingName}
      items={items}
      onAskRouter={onSendPrompt}
      onCloseCollaboration={handleCloseCollaboration}
      onDiscuss={handleDiscuss}
      onDismiss={handleDismiss}
      onExecute={handleExecute}
      onLeaveCollaboration={handleLeaveCollaboration}
      onOpenCollaboration={handleOpenCollaboration}
      onOpenSource={handleOpenSource}
      onOpenTaskPage={handleOpenTaskPage}
      onPreviewTask={handlePreviewTask}
      onOpenUrl={onOpenInCommaBrowser}
      people={homePeople}
      peopleEnabled={peopleEnabled}
      tasks={homeTasks}
      {...(personalRecommendations
        ? {
            // Before the workspace is known the briefing is not read yet:
            // the deck waits blank instead of saying it is cleared.
            briefing,
            calendarConnected: upcomingMeetings.calendarConnected,
            onConnectApps,
            upcomingMeetings: upcomingMeetings.meetings,
            upcomingMeetingsError: upcomingMeetings.error,
            upcomingMeetingsLoading: upcomingMeetings.loading,
            ...(workspaceId
              ? { isRefreshingBriefing, onRefreshBriefing, refreshBriefingDisabled }
              : {}),
          }
        : {})}
      {...(homeSpaces
        ? { onOpenTasks: () => void navigate({ to: "/tasks" }), onOpenWidget }
        : {})}
      renderRouterChat={renderRouterChat}
      renderTaskPreview={renderTaskPreview}
      surfaceActive={surfaceActive}
      workspaceId={workspaceId ?? ""}
      stagedPromptTexts={stagedPromptTexts}
    />
  );
});
