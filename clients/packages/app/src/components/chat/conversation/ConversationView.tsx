import { useCall, useTopic } from "@comma/core-client";
import type { QuestionCardAnswer } from "../channel/ChatChannel";
import {
  QuestionCardActionsContext,
  QuestionCardAttachmentsContext,
  type QuestionCardActions,
} from "../question/QuestionCardContext";
import { AgentBrowserPanel, AgentBrowserTrigger } from "./browser/AgentBrowserPanel";
import {
  agentBrowserId,
  agentBrowserPlace,
  hasAgentBrowserAutoOpened,
  markAgentBrowserAutoOpened,
  markAgentBrowserClosed,
  recordAgentBrowserOrigin,
  setAgentBrowserPlace,
  useAgentBrowserClosed,
  useAgentBrowserPlace,
} from "./browser/agentBrowserPlace";
import { FloatingAgentBrowser } from "./browser/FloatingAgentBrowser";
import { useSessionBrowser } from "./browser/useSessionBrowser";
import {
  MediaMenuContext,
  mediaElementSource,
  useMediaContextMenu,
  type MediaMenuSource,
} from "../../file-preview/useMediaContextMenu";
import { measureImageBlobDimensions } from "../../whiteboard/cropExport";
import {
  captureLoadedVideoSnapshot,
  detectBlobImageMime,
  inferVideoMimeType,
  type DecodedVideoInfo,
} from "../../whiteboard/mediaDrop";
import { whiteboardMediaFileStem } from "../../whiteboard/mediaTitle";
import { createCoreWhiteboardClient } from "../../whiteboard/whiteboardApi";
import {
  defaultConversationBoardId,
  whiteboardTaskConversationId,
} from "../../whiteboard/engine/schema";
import {
  enqueueIncomingWhiteboardBatch,
  enqueueIncomingWhiteboardImage,
  getLoadedWhiteboardIndex,
  isMediaSourceOnLoadedWhiteboard,
  isWhiteboardBatchApplying,
  isWhiteboardPanelActive,
  patchIncomingVideoPoster,
  recordWhiteboardSendToChat,
  subscribeLoadedWhiteboardIndex,
  subscribeWhiteboardBatchApplying,
  subscribeWhiteboardPanelActive,
  tryAcquireWhiteboardBatchApply,
  whiteboardMediaSourceKey,
  type IncomingWhiteboardImage,
} from "../../whiteboard/whiteboardStore";
import {
  extractTaskWhiteboardMediaItems,
  resolveRouterMediaTargetTask,
} from "../../whiteboard/routerMediaTargetTask";
import {
  pressedMedia,
  whiteboardBoardKey,
  whiteboardFly,
} from "../../whiteboard/whiteboardFlyTransition";
import {
  DynamicUiDraftContext,
  DynamicUiLinkContext,
  DynamicUiLinkMenuContext,
} from "../dynamic-ui/DynamicUiWidget";
import { withWidgetDraft } from "../dynamic-ui/widgetDraft";
import { HomeLayout } from "../../home/HomeRailFolds";
import { isHomeWidgetAssistantTurn } from "../../home/spaces/widgetRequest";
import { ConversationParticipants } from "../session-history/SessionHistory";
import {
  useOptionalChatSidebarActions,
  type ChatSidebarHost,
} from "../../chat-sidebar/ChatSidebarContext";
import { useOptionalRouterChatFloatingActions } from "../../router-floating/RouterChatFloatingContext";
import { getNativeBridge } from "@comma/native-bridge";
import { CodingPullRequestPrompt } from "../tasks/CodingPullRequestPrompt";
import {
  DocImportPrompt,
  useDocImportAccess,
  useDraftDocLink,
} from "../tasks/DocImportPrompt";
import { noteDocSnapshotChange } from "../tasks/docSnapshotChanges";
import { publishCodingTaskFacts } from "../tasks/CodingSession";
import { useRouter } from "@tanstack/react-router";
import { useCommaSettingsOverlay } from "../../settingsOverlay";
import { acceptedSendPromise } from "./sendAcceptance";
import type {
  ChatConversationFile,
  ChatTaskRunChoice,
  ManualTaskStatus,
} from "@comma/chat-contract";
import { useStageTaskStatus } from "../../../product-inbox";
import type {
  ComposerDraftFill,
  ComposerDraftSource,
  ConversationViewState,
} from "../composer/conversationDraft";
import { useTaskSummary } from "../../tasks/useTaskArchive";
import {
  ComposerDocksVeiledContext,
  ThreadRequestMessageIdContext,
  ThreadWhiteboardOpenContext,
  type ThreadWhiteboardMediaCheckTarget,
  type ThreadWhiteboardOpenFn,
  type ThreadWhiteboardOpenTarget,
} from "../thread/threadContexts";
import { useTaskSequenceEntry } from "../../tasks/taskSequence";
import { TaskShareButton } from "../../tasks/TaskShareButton";
import { TaskMembers, useMembership, useTogetherRole } from "../../people/TaskMembers";
import { taskLoopStanding, taskLoopStop } from "../../tasks/taskLoopLabels";
import {
  messages as liveMessages,
  taskStatusLabel as taskStatusLabelOf,
} from "@comma/i18n";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import type { AiInputAttachment } from "@comma/ui/components/ai-input";
import { Badge } from "@comma/ui/components/Badge";
import { Button } from "@comma/ui/components/Button";
import { OverlayBoundaryProvider } from "@comma/ui/components/portal";
import { uiClock } from "@comma/ui/clock";
import { cx, isImeKeyEvent } from "@comma/ui/components/utils";
import { ContentHeader } from "@comma/ui/components/content-header";
import { LoadingCircleIcon } from "@comma/ui/components/icons";
import { useFileDrop } from "@comma/ui/components/ai-input/files/useFileDrop";
import { TitleSwap } from "@comma/ui/components/title-swap";
import { CommaLogoAnimation } from "@comma/ui/components/comma-mascot";
import {
  CopyContextMenu,
  LinkContextMenu,
  type CopyContextMenuAction,
  type LinkContextMenuAction,
  useTextEditContextMenuState,
} from "@comma/ui/components/menu";
import {
  MarkdownStreamLinkDecoratorContext,
  type MarkdownStreamLinkDecorator,
} from "@comma/ui/components/markdown-stream";
import {
  SelectionActionBar,
  type SelectionActionBarAction,
} from "@comma/ui/components/selection-action-bar";
import { taskStatusBucket, taskStatusIcon } from "@comma/ui/components/task-workspace";
import { copyWithFeedback, toast } from "@comma/ui/components/toast";
import { isReducedMotionEnabled } from "@comma/ui/tokens";
import {
  memo,
  useCallback,
  useEffect,
  useId,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  useSyncExternalStore,
  type ComponentProps,
  type MouseEvent as ReactMouseEvent,
  type ReactNode,
} from "react";
import type { CommaSkill, CommaTaskLabelProposal } from "@comma/core/api-schemas";
import type { ChatSuggestion, TaskFile } from "@comma/core/contract";
import { filePreviewKind } from "../../file-preview/FilePreviewContent";
import { sentDocuments } from "../../chat-sidebar/sentDocuments";
import { createConversationAnalytics } from "../../../analytics/experience";
import { beginCommaMessageSend } from "../../../analytics/client";
import { FocusComputerUseScreens } from "../../remote-screen/WorkerComputerUseScreen";
import { CodingScreenInline } from "../tasks/CodingScreenInline";
import { useChatCreatedTasks } from "../tasks/useChatCreatedTasks";
import { useCodingScreenLive } from "../tasks/useCodingScreenLive";
import { usePlanSignInWorkspace } from "../../models/planSignIn";
import { ParticipantStatusSlot } from "../thread/activity/ActivityLine";
import { ChatMediaGeneratingCard } from "../thread/activity/ChatMediaGeneratingCard";
import {
  MediaLandingContext,
  useMediaGeneration,
} from "../thread/activity/chatMediaGeneration";
import { ShellIconButton } from "../../ShellIconButton";
import { TaskRunDialog } from "../tasks/TaskRunDialog";
import { TaskRunSwitchContext, TaskTurnFailureContext } from "../tasks/taskRunSwitch";
import type { ActivityFocusTask } from "../thread/activity/activityFocus";
import {
  useActivityFocus,
  useDelegatedMediaGeneration,
} from "../thread/activity/useActivityFocus";
import {
  ThreadWorkerNameContext,
  ThreadWorkerSessionsContext,
  ThreadWorkerVendorContext,
} from "../thread/threadContexts";
import { ChatBanner } from "./ChatBanner";
import { isStaleChatSessionError, useChatProductLease } from "../ChatProvider";
import { useOptionalCommaClientSettings } from "../../commaClientSettings";
import { CreditWarningToast } from "../../billing/CreditWarningToast";
import {
  inferExhaustionScopeFromSummary,
  OUT_OF_CREDITS_TOAST_ID,
  showOutOfCreditsToast,
  type CreditsStopContext,
} from "../../billing/outOfCredits";
import { usePeopleEnabled, useWorkspaces } from "../../activeWorkspace";
import {
  FUNDING_STOP_TOAST_ID,
  fundingStopKind,
  showFundingStopToast,
  type FundingStopKind,
} from "../../billing/fundingStops";
import { ChatLinkHoverCard } from "../thread/inline/ChatLinkHoverCard";
import {
  ChatLabelProposals,
  conversationLabelProposals,
} from "../tasks/labels/ChatLabelProposals";
import { groupLabelProposalsByAnchor } from "../tasks/labels/labelProposalAnchor";
import { useTaskLabelsCatalog } from "../tasks/labels/useTaskLabelsCatalog";
import { ChatTaskDock, type ChatTaskDockReplyOptions } from "../tasks/ChatTaskDock";
import {
  useRouterThreadHost,
  useRouterThreadScope,
} from "../../router-threads/routerThreadHost";
import { HomeRouterThreadSidebar } from "../../router-threads/RouterThreadSidebar";
import { RouterThreadBarContext } from "../../router-threads/ThreadReplyBar";
import { ChatTaskCardsContext, useChatTaskCards } from "../tasks/chatTaskCards";
import type { TaskDetailsStatusState } from "../tasks/TaskDetailsPanel";
import { stateSwapExitMs, useLeaving } from "../motion/useLeaving";
import type { TasksFilterLink } from "../../tasks/taskChips";
import {
  TaskPanelBody,
  TaskPanelToggle,
  useTaskPanelFold,
} from "../tasks/TaskPanelFold";
import { useTaskActivity } from "../tasks/useTaskActivity";
import { Composer } from "../composer/Composer";
import {
  useWidgetMode,
  useWidgetModeActive,
  type WidgetModeScope,
} from "../composer/useWidgetMode";
import { HomeWidgetAnswers } from "../../home/spaces/HomeWidgetAnswers";
import { attachTransferredFiles } from "../composer/fileIntake";
import { createChatDraftQuote, type ChatDraftQuote } from "../composer/draftQuotes";
import {
  composeMessageWithSelections,
  draftUploadCount,
  noteSelectionsSent,
  selectionFiles,
  selectionsFit,
  useSayFilesBesideSelections,
  useConversationDraftSelections,
} from "../composer/draftSelections";
import { documentVersionsToCarry } from "../../chat-sidebar/documentCarry";
import { savedDocumentEdits } from "../../chat-sidebar/savedDocumentEdits";
import {
  composeMessageWithSnippets,
  createChatDraftSnippet,
  snippetAttachedTexts,
  useConversationDraftSnippets,
  type ChatDraftSnippet,
  type ComposerDraftSnippets,
} from "../composer/draftSnippets";
import { useChatSelectionQuote } from "./useChatSelectionQuote";
import { useTouchLongPressMenu } from "./useTouchLongPressMenu";
import {
  canReplyTo,
  replyThreadSendTarget,
  threadRootOf,
  type ReplyThreadSelection,
} from "../thread/replies/replyThread";
import {
  ConversationThread,
  type ChatOutgoingLaunch,
} from "../thread/ConversationThread";
import {
  measureOutgoingBubbleSource,
  measureOutgoingTranscriptAnchor,
} from "../motion/outgoingBubbleMotion";
import {
  InlineTaskLinkAdapterProvider,
  renderInlineTaskLink,
  routeInlineTaskLinkAdapter,
  type InlineTaskLinkAdapter,
} from "../thread/inline/MessageInlineElements";
import type {
  AttachmentUploadInput,
  ChatImagePreviewRef,
  ChatMessage,
  ResolvedConversationRef,
  ChatParticipantStatus,
  ChatWorkerSession,
  LocalFilePreview,
} from "@comma/core/chat";

import {
  isInteractiveChatMessageTarget,
  resolveChatMessageArticleFromEventTarget,
  resolveChatMessageCopyText,
  resolveChatMessageSelectionShare,
  resolveChatMessageText,
  resolveShareSourceTitle,
  type ChatSelectionSharePayload,
} from "./chatMessageContextMenu";
import { exceedsShareCardLimit, MAX_SHARE_CHARS } from "../share-image/shareTextLayout";
import { TextShareImageDialog } from "../share-image/TextShareImageDialog";
import {
  copyTextToClipboard,
  isExternalUrl,
  openUrlInExternalBrowser,
  resolveHttpLinkFromEventTarget,
  resolveSystemFileLinkFromEventTarget,
} from "../thread/inline/linkActions";
import { ProactiveReceiptContext } from "../thread/inline/proactiveReceipts";
import { useProactiveReceipts } from "../thread/inline/useProactiveReceipts";
import {
  composeMessageWithAttachedTexts,
  composeMessageWithQuotes,
  isTranscodedImageAttachment,
} from "@comma/core/chat";
import { useComposerMentionSources } from "../composer/useComposerMentionSources";
import { conversationMessageTurnKey } from "@comma/core/chat";
import { ChatSuggestionChips } from "../suggestions/ChatSuggestionChips";
import {
  AgentRequestCardsContext,
  useAgentRequests,
} from "../requests/useAgentRequests";
import {
  AgentBrowserRequestContext,
  type AgentBrowserRequestContextValue,
} from "../requests/AgentRequestCard";
import { useChatSuggestions } from "../suggestions/useChatSuggestions";
import { workerStarting } from "../thread/activity/workerStarting";
import { useMarkLoadedTaskReviewSeen } from "../tasks/useMarkLoadedTaskReviewSeen";
import { useMarkHomeRouterRead } from "./useMarkHomeRouterRead";
import {
  MiniAppTaskContext,
  useShareMiniAppTask,
  type MiniAppTaskState,
} from "../../apps/MiniAppMessageCard";
import { MiniAppDraftContext } from "../../apps/MiniAppFrame";

export type ConversationViewActions = {
  acceptTaskReview?: (reviewVersion: number) => unknown;
  /** Ends the Task by hand at the exact version the viewer saw. */
  setTaskStatus?: (status: ManualTaskStatus, expectedUpdatedAt: number) => unknown;
  /** Runs the Task on another model; fails with why not. Absent where this host cannot. */
  setTaskRun?: (run: ChatTaskRunChoice) => Promise<unknown>;
  /** Files for the draft, or with `questionMessageId` for that question card's other answer. */
  attachFiles?: (files: AttachmentUploadInput[], questionMessageId?: string) => unknown;
  /** Message attachments for the draft, by reference (Add to Context on a message's file). */
  attachConversationFiles?: (files: ChatConversationFile[]) => unknown;
  /** Replaces the Task's labels; absent when this host cannot edit labels. */
  setTaskLabels?: (labelIds: string[]) => unknown;
  discard: (clientRequestId: string) => unknown;
  pickAttachments?: () => unknown;
  previewLocalFile?: (
    previewRef: ChatImagePreviewRef,
    signal?: AbortSignal
  ) => Promise<LocalFilePreview | undefined>;
  /** Reads the messages before the oldest one the transcript holds. */
  older?: () => unknown;
  /** Reads a Task's history before the transcript held, for its Activity alone. */
  readTaskActivity?: () => unknown;
  refresh: () => unknown;
  removeAttachment: (id: string, questionMessageId?: string) => unknown;
  retry: (clientRequestId: string) => unknown;
  retryAttachment: (id: string, questionMessageId?: string) => unknown;
  /** Answers a question card; absent where cards are shown but not answered. */
  answerQuestion?: (answer: QuestionCardAnswer) => Promise<unknown>;
  send: (
    text: string,
    options?: {
      /** The id the message goes under; a send under one fails where nothing went. */
      clientRequestId?: string;
      consumeDraft?: boolean;
      /** Files that go with this message alone, apart from the draft. */
      files?: { bytes: Uint8Array; name: string; size: number }[];
      replyToMessageId?: string;
      skills?: { location: string }[];
    }
  ) => unknown;
  setDraft: (draft: string) => unknown;
  /** Async hosts that hide the channel result record send analytics at that boundary. */
  tracksSendAnalytics?: boolean;
  /** Whether the host re-encodes HEIC/HEIF before upload; browsers cannot. */
  transcodesImages?: boolean;
};

export type ComposerDraftRequest = { text: string };

export type ConversationComposerPresentation = {
  disabled?: boolean | undefined;
  /**
   * Each new value writes its text after the draft, with the caret after it. `entry` says the text was written outside
   * this app: the message sent from the draft reports it.
   */
  draftRequest?: ComposerDraftRequest | undefined;
  feedback?: ReactNode;
  /** Each new value focuses the composer's prompt. */
  focusRequest?: number | undefined;
  placeholder?: string | undefined;
  /** The conversation's snippets, when a surface beside it also stages them. */
  snippets?: ComposerDraftSnippets | undefined;
  submitDisabled?: boolean | undefined;
};

/** Delay before showing the centered loading mark so fast local IPC transitions do not flash a spinner. */
const NO_MESSAGES: readonly ChatMessage[] = [];
const LOADING_SPINNER_DELAY_MS = 150;

export const ConversationView = memo(function ConversationView({
  actions,
  composerPresentation,
  conversationId: selectedConversationId,
  draftSource,
  groupId,
  headerTrailing,
  inlineTaskLinkAdapter,
  leadingPanel,
  onOpenPage,
  live = false,
  state,
  surfaceActive = true,
  trailingPanel,
  variant = "route",
  homeWorkspaceId,
  workspaceId,
  skills = [],
  onOpenConversationRef,
  onOpenInCommaBrowser,
  onOpenTasksFilter,
  outgoingMotion,
  outgoingPlaybackRate = 1,
  revealMessageId,
}: {
  actions: ConversationViewActions;
  composerPresentation?: ConversationComposerPresentation | undefined;
  /** Selected identity is available before the runtime loads its history. */
  conversationId?: string | undefined;
  /** The composer's draft; only the composer subscribes to it. */
  draftSource: ComposerDraftSource;
  groupId?: string | undefined;
  /** Route controls at the header's trailing end, such as the Task sequence. */
  headerTrailing?: ReactNode;
  inlineTaskLinkAdapter?: InlineTaskLinkAdapter | undefined;
  leadingPanel?: ReactNode;
  /**
   * A rail's way to its conversation's own page: the button floats in the
   * transcript's top-right corner, with the Task details trigger.
   */
  onOpenPage?: (() => void) | undefined;
  /**
   * The view shows the core's live data (link previews, the Task panel, label proposals, the agent's browser,
   * attachments). A static view (a share preview) shows only what it was given.
   */
  live?: boolean | undefined;
  onOpenConversationRef?:
    | ((conversationRef: ResolvedConversationRef) => void)
    | undefined;
  /** Opens an http(s) URL in Comma's embedded browser sidebar. */
  onOpenInCommaBrowser?: ((url: string) => void) | undefined;
  /** Opens the Tasks page narrowed to a label or platform chip of the Task. */
  onOpenTasksFilter?: ((filter: TasksFilterLink) => void) | undefined;
  outgoingMotion?: import("@comma/ui/tokens").MessageSendMotionConfig | undefined;
  outgoingPlaybackRate?:
    | import("../motion/outgoingBubbleMotion").OutgoingBubblePlaybackRate
    | undefined;
  /** A Message to show once the transcript is there, and again whenever it changes (a search's matches); an older one is read first. */
  revealMessageId?: string | undefined;
  state: ConversationViewState;
  /** False while a retained surface is mounted but not visible to the reader. */
  surfaceActive?: boolean | undefined;
  skills?: CommaSkill[];
  trailingPanel?: ReactNode;
  variant?: "home" | "route" | "rail";
  /** The workspace of the Home whose left side stands beside this, known before its chat is. */
  homeWorkspaceId?: string | undefined;
  workspaceId?: string | undefined;
}) {
  const observeAnalytics = useMemo(
    () => createConversationAnalytics(variant),
    [variant]
  );
  useEffect(
    () => observeAnalytics(state, surfaceActive),
    [observeAnalytics, state, surfaceActive]
  );
  // Its actions only: the view does not show the sidebar, so the sidebar's own changes do not render it.
  const sidebar = useOptionalChatSidebarActions();
  const productLease = useChatProductLease();
  const clientSettings = useOptionalCommaClientSettings();
  const sessionHistories =
    clientSettings?.sessionHistoryEnabled === true && Boolean(productLease);
  const whiteboardEnabled = clientSettings?.whiteboardEnabled === true;
  const router = useRouter({ warn: false });
  const { openSettings } = useCommaSettingsOverlay();
  const routeRef = useRef<HTMLElement | null>(null);
  const [composerModeHost, setComposerModeHost] = useState<HTMLDivElement | null>(null);
  const threadMessagesRef = useRef(state.messages);
  threadMessagesRef.current = state.messages;
  const findRequestMessageId = useCallback(
    (clientRequestId: string) =>
      threadMessagesRef.current.find(
        (m) => m.role === "user" && m.clientRequestId === clientRequestId
      )?.messageId,
    []
  );
  const [chatPane, setChatPane] = useState<HTMLDivElement | null>(null);
  const messages = useCommaMessages();
  const locale = useCommaLocale();
  const callCore = useCall();
  const workspacesValue = useWorkspaces(surfaceActive);
  const conversationWorkspace = useMemo(
    () =>
      workspaceId
        ? workspacesValue?.workspaces.find((w) => w.id === workspaceId)
        : undefined,
    [workspaceId, workspacesValue?.workspaces]
  );
  const activeCreditsStopWorkspaceId = useMemo(() => {
    const statuses =
      state.participantStatuses ??
      (state.participantStatus ? [state.participantStatus] : []);
    for (const status of statuses) {
      if (
        status.state === "error" &&
        fundingStopKind(status.issue, status.issueDetail) === "credits" &&
        !status.issueDetail?.exhaustionScope &&
        status.issueDetail?.workspaceId
      ) {
        return status.issueDetail.workspaceId;
      }
    }
    return undefined;
  }, [state.participantStatus, state.participantStatuses]);
  const eventBilling = useTopic(
    surfaceActive && activeCreditsStopWorkspaceId
      ? { topic: "billing", prefer: activeCreditsStopWorkspaceId }
      : null
  ).value;
  const resolveCreditsContext = useCallback(
    (detail?: {
      exhaustionScope?: CreditsStopContext["exhaustionScope"] | undefined;
      workspaceId?: string | undefined;
    }): CreditsStopContext | undefined => {
      const explicitWsId = detail?.workspaceId;
      const targetWs = explicitWsId
        ? workspacesValue?.workspaces.find((w) => w.id === explicitWsId)
        : conversationWorkspace;
      const isTeam =
        targetWs?.kind === "team" ||
        (eventBilling?.status === "ready" &&
          explicitWsId !== undefined &&
          eventBilling.workspace.id === explicitWsId &&
          eventBilling.summary.managed_by_org === true);
      // Only infer exhaustion scope from billing summary when the event explicitly names its workspace;
      // legacy events lacking both exhaustionScope and workspaceId fall back to generic team copy in team views.
      const summaryScope =
        !detail?.exhaustionScope &&
        eventBilling?.status === "ready" &&
        explicitWsId !== undefined &&
        eventBilling.workspace.id === explicitWsId
          ? inferExhaustionScopeFromSummary(eventBilling.summary)
          : undefined;
      const exhaustionScope = detail?.exhaustionScope ?? summaryScope;
      if (!isTeam && !exhaustionScope) return undefined;
      return { isTeamWorkspace: isTeam, exhaustionScope };
    },
    [conversationWorkspace, eventBilling, workspacesValue?.workspaces]
  );
  const announcedCreditFailures = useRef(new Set<string>());
  useEffect(() => {
    if (!surfaceActive) return;
    const failures = new Set(
      state.pending
        .filter(
          (pending) =>
            pending.status === "failed" &&
            (pending.failureAction === "billing" ||
              pending.error === liveMessages.chat_insufficient_credits())
        )
        .map((pending) => pending.clientRequestId)
    );
    if ([...failures].some((id) => !announcedCreditFailures.current.has(id))) {
      showOutOfCreditsToast(undefined, resolveCreditsContext());
    }
    announcedCreditFailures.current = failures;
  }, [resolveCreditsContext, state.pending, surfaceActive]);
  // A participant that stops mid-request for lack of funds raises the matching
  // toast once per stop in this view: Comma credits, the provider account
  // behind the member's own key, or an external runtime's own subscription.
  // The toast names the provider and Profile when the runtime published them.
  // When the last stop of a kind clears (the participant runs again), its toast
  // is withdrawn: it keeps an action, so it would otherwise stay up.
  const announcedFundingStops = useRef(new Map<string, FundingStopKind>());
  useEffect(() => {
    if (!surfaceActive) return;
    const statuses =
      state.participantStatuses ??
      (state.participantStatus ? [state.participantStatus] : []);
    const stops = new Map<string, ChatParticipantStatus>();
    const kinds = new Map<string, FundingStopKind>();
    for (const status of statuses) {
      const kind =
        status.state === "error"
          ? fundingStopKind(status.issue, status.issueDetail)
          : undefined;
      if (kind) {
        const detail = status.issueDetail;
        const resolved = resolveCreditsContext(detail);
        const key = [
          status.participantId,
          status.issue,
          detail?.source,
          detail?.profileId,
          detail?.resetAt,
          resolved?.exhaustionScope ?? detail?.exhaustionScope,
          resolved?.isTeamWorkspace ? "team" : "std",
          detail?.workspaceId,
        ].join(":");
        stops.set(key, status);
        kinds.set(key, kind);
      }
    }
    for (const [key, status] of stops) {
      if (!announcedFundingStops.current.has(key)) {
        showFundingStopToast(status, resolveCreditsContext(status.issueDetail));
      }
    }
    const before = new Set(announcedFundingStops.current.values());
    const now = new Set(kinds.values());
    if (
      before.has("credits") &&
      !now.has("credits") &&
      announcedCreditFailures.current.size === 0
    ) {
      toast.dismiss(OUT_OF_CREDITS_TOAST_ID);
    }
    const quota = (set: Set<FundingStopKind>) =>
      set.has("provider") || set.has("subscription");
    if (quota(before) && !quota(now)) toast.dismiss(FUNDING_STOP_TOAST_ID);
    announcedFundingStops.current = kinds;
  }, [
    resolveCreditsContext,
    state.participantStatus,
    state.participantStatuses,
    surfaceActive,
  ]);
  // A plan signed out under this chat, or signed in again since: the window's own notice of it follows at once. Each
  // stop is told once, by when its participant came to it.
  const signedOut = (
    state.participantStatuses ??
    (state.participantStatus ? [state.participantStatus] : [])
  )
    .filter(
      (status) =>
        status.state === "error" &&
        status.issue === "subscription_authentication_required"
    )
    .map((status) => `${status.participantId}:${status.updatedAt}`)
    .join();
  const planWorkspace = usePlanSignInWorkspace(surfaceActive)(workspaceId);
  const knownSignedOut = useRef("");
  useEffect(() => {
    if (!surfaceActive || !planWorkspace || knownSignedOut.current === signedOut)
      return;
    knownSignedOut.current = signedOut;
    void callCore("providerWarning.refresh", { workspace: planWorkspace }).catch(
      () => undefined
    );
  }, [callCore, planWorkspace, signedOut, surfaceActive]);
  const browserPanelId = useId();
  const syncWarningToastId = `chat-sync-warning-${useId()}`;
  const heicToastId = `chat-heic-unsupported-${useId()}`;
  const optionalFloatingRouterActions = useOptionalRouterChatFloatingActions();
  const resolvedInlineTaskLinkAdapter = useMemo<InlineTaskLinkAdapter>(() => {
    if (inlineTaskLinkAdapter) return inlineTaskLinkAdapter;
    return {
      ...routeInlineTaskLinkAdapter,
      previewBoundaryRef: routeRef,
      openTask: router
        ? (target) => {
            if (variant === "home") {
              optionalFloatingRouterActions?.close();
            }
            void router.navigate({
              params: {
                conversationId: target.conversationId,
                groupId: target.groupId,
                workspaceId: target.workspaceId,
              },
              to: "/tasks/$workspaceId/$groupId/$conversationId",
            });
          }
        : undefined,
      openInSidebar: onOpenConversationRef
        ? ({ conversationId, groupId: targetGroupId, title }) =>
            onOpenConversationRef({
              conversationId,
              groupId: targetGroupId,
              kind: "agent_task",
              title,
            })
        : undefined,
    };
  }, [
    inlineTaskLinkAdapter,
    onOpenConversationRef,
    optionalFloatingRouterActions,
    router,
    variant,
  ]);
  const mountedRef = useRef(false);
  const previousAssistantMessageId = useRef<string | undefined>(undefined);
  const [replyAnnouncementId, setReplyAnnouncementId] = useState(0);
  const [acceptingTask, setAcceptingTask] = useState<{
    conversationId: string;
    reviewVersion: number;
  }>();
  const [acceptTaskError, setAcceptTaskError] = useState<{
    conversationId: string;
    reviewVersion: number;
  }>();
  // A manual status change shows at once. The chosen status stands in for the
  // canonical one until the Task's version moves on or the request fails.
  const [settingTaskStatus, setSettingTaskStatus] = useState<{
    conversationId: string;
    settled: boolean;
    status: ManualTaskStatus;
    version: number;
  }>();
  const [taskStatusError, setTaskStatusError] = useState<{
    conversationId: string;
    status: string | undefined;
  }>();
  const linkMenuUrlRef = useRef<string | null>(null);
  const linkMenuMessageTextRef = useRef<string>("");
  const linkMenuMessageIdRef = useRef<string | undefined>(undefined);
  const copyMenuTextRef = useRef<string>("");
  const replyMenuTargetRef = useRef<ReplyThreadSelection | null>(null);
  const shareMenuPayloadRef = useRef<ChatSelectionSharePayload | null>(null);
  const [shareImageState, setShareImageState] = useState<{
    isOpen: boolean;
    payload: ChatSelectionSharePayload | null;
  }>({ isOpen: false, payload: null });
  const {
    isOpen: isLinkMenuOpen,
    pointerOffsets: linkMenuPointerOffsets,
    handleOpenChange: setLinkMenuOpen,
    openAtPointer: openLinkMenuAtPointer,
  } = useTextEditContextMenuState({
    isEnabled: true,
    preserveTextSelection: true,
  });
  const {
    isOpen: isCopyMenuOpen,
    pointerOffsets: copyMenuPointerOffsets,
    handleOpenChange: setCopyMenuOpen,
    openAtPointer: openCopyMenuAtPointer,
  } = useTextEditContextMenuState({
    isEnabled: true,
    preserveTextSelection: true,
  });
  const [outgoingLaunches, setOutgoingLaunches] = useState<ChatOutgoingLaunch[]>([]);
  // Home is the Comma assistant product surface, not a named conversation. Its
  // identity must not inherit a persisted, potentially unlocalized chat title.
  const homeSurfaceLabel = variant === "home" ? messages.home_region() : undefined;
  const terminalError = state.status === "error" && state.errorKind !== "network";
  const canonicalTask = useTaskSummary(
    groupId ?? state.conversation?.group_id ?? "",
    selectedConversationId ??
      (state.conversation?.kind === "agent_task" ? state.conversation.id : ""),
    // The selected channel already owns the detail request. A cold view reads
    // existing list/reference facts without starting another request lane.
    { fetch: state.conversation?.kind === "agent_task" }
  );
  // Reuse the title the adjacent Inbox or Tasks list already rendered so frame 0
  // neither flashes a header skeleton nor flashes an older title from a stale
  // local `chat.peekKept` snapshot while the live conversation catches up.
  // Strictly display-only: canonical `taskSummary` and `presentation` still own
  // `isTask`, `TaskShareButton`, archive state, and Task details.
  const sequenceEntry = useTaskSequenceEntry(
    groupId ?? state.conversation?.group_id,
    selectedConversationId
  );
  // Summary facts describe the Task; they never establish loaded history,
  // review visibility, or permission to perform detail-dependent actions.
  const taskSummary =
    canonicalTask?.kind === "agent_task" && !terminalError ? canonicalTask : undefined;
  const presentation = state.conversation ?? taskSummary;
  const isTask = presentation?.kind === "agent_task";
  const taskSummaryIsNewer =
    taskSummary !== undefined &&
    (taskSummary.updated_at ?? 0) >= (state.conversation?.updated_at ?? 0);
  const canonicalTitle =
    (taskSummaryIsNewer && taskSummary?.title) || presentation?.title || undefined;
  const canonicalTitleVersion =
    taskSummaryIsNewer && taskSummary?.title
      ? taskSummary.updated_at
      : presentation?.updated_at;
  const sequenceTitle =
    !terminalError && sequenceEntry?.title ? sequenceEntry.title : undefined;
  const sequenceTitleIsNewer =
    sequenceTitle !== undefined &&
    (!canonicalTitle ||
      (sequenceEntry?.archiveVersion !== undefined &&
        sequenceEntry.archiveVersion > (canonicalTitleVersion ?? 0)));
  const resolvedTitle = sequenceTitleIsNewer ? sequenceTitle : canonicalTitle;
  const title = homeSurfaceLabel ?? (resolvedTitle || messages.chat_default_title());
  const taskStatus = taskSummaryIsNewer
    ? taskSummary.status
    : state.conversation?.status;
  const taskVersion = taskSummaryIsNewer
    ? taskSummary.updated_at
    : state.conversation?.updated_at;
  // A share card names the Task it quotes by the Task's latest title.
  const shareSourceTitle = resolveShareSourceTitle(state.conversation, taskSummary);
  const isArchived = isTask && taskStatus === "archived";
  // A Loop Task's Loop, as the core read it into the Task's summary.
  const taskLoop = taskSummary?.loop;
  const taskConversationId = state.conversation?.id;
  // A Home or chat is no Task: it reads no Task's people.
  const peopleTaskId = isTask ? taskConversationId : undefined;
  // A Task together another person hosts: the member sees its conversation and its people, nothing else of theirs.
  const peopleEnabled = usePeopleEnabled();
  const taskGroupId = groupId ?? state.conversation?.group_id;
  // A Task started with people says so in its summary (or loaded conversation before summary arrives): only such a Task reads its people.
  const togetherMembers = taskSummaryIsNewer
    ? (taskSummary?.together ?? state.conversation?.together)
    : (state.conversation?.together ?? taskSummary?.together);
  const togetherTask = (togetherMembers?.length ?? 0) > 0;
  // Who left or was taken out, as the Task says it: only that reads its people again.
  const memberChanges = useMemo(
    () => state.messages.filter((message) => message.memberChange).length,
    [state.messages]
  );
  const membership = useMembership(peopleTaskId, taskGroupId);
  const togetherRole = useTogetherRole(
    peopleTaskId,
    workspaceId,
    taskGroupId,
    togetherTask
  );
  const taskReviewVersion = state.conversation?.review_version;
  // A deployed app's card offers Publish while this Task is in review.
  const miniAppTask = useMemo<MiniAppTaskState | undefined>(
    () =>
      isTask && taskConversationId
        ? {
            conversationId: taskConversationId,
            status: taskStatus,
            reviewVersion: taskReviewVersion,
            ...(togetherRole !== undefined && taskGroupId
              ? { collaboration: { group: taskGroupId, task: taskConversationId } }
              : {}),
          }
        : undefined,
    [
      isTask,
      taskConversationId,
      taskStatus,
      taskReviewVersion,
      togetherRole,
      taskGroupId,
    ]
  );
  // The right panel, outside this view, offers Publish for the apps this Task built.
  useShareMiniAppTask(miniAppTask);
  const optimisticTaskStatus =
    settingTaskStatus !== undefined &&
    settingTaskStatus.conversationId === taskConversationId &&
    settingTaskStatus.version === taskVersion
      ? settingTaskStatus
      : undefined;
  const shownTaskStatus = optimisticTaskStatus?.status ?? taskStatus;
  // A Task together closed (done, or cancelled by its host): only its host reopens it.
  const togetherDone =
    shownTaskStatus === "completed" ||
    shownTaskStatus === "ready_for_review" ||
    shownTaskStatus === "cancelled";
  // A Team Workspace's Task together takes read-only snapshots of Feishu or Lark documents, until it is closed
  // (cancelled or archived): a document link written in its message offers one. A personal one never does.
  const docImportAccess = useDocImportAccess(
    taskGroupId,
    taskConversationId,
    togetherRole
  );
  const docImportsOpen =
    docImportAccess !== undefined && shownTaskStatus !== "cancelled" && !isArchived;
  const draftDocLink = useDraftDocLink(draftSource, docImportsOpen);
  const headerTaskStatus =
    isTask && shownTaskStatus
      ? taskStatusBucket(shownTaskStatus, {
          loopState: taskLoop?.state,
        })
      : undefined;
  // A Task in progress whose Loop stopped does not run: the header says why.
  // An active or pending Loop waiting between runs shows its standing trigger instead of "In progress".
  const taskStop = headerTaskStatus
    ? taskLoopStop(headerTaskStatus, taskLoop, messages)
    : undefined;
  const taskStanding = headerTaskStatus
    ? taskLoopStanding(headerTaskStatus, taskLoop, messages, locale)
    : undefined;
  const taskStatusLabel =
    isTask && shownTaskStatus
      ? (taskStop?.text ??
        taskStanding?.text ??
        taskStatusLabelOf(shownTaskStatus, locale))
      : undefined;
  const canAcceptTask =
    isTask &&
    !isArchived &&
    state.conversation?.status === "ready_for_review" &&
    typeof taskReviewVersion === "number" &&
    Number.isInteger(taskReviewVersion) &&
    taskReviewVersion > 0 &&
    // A Task whose Loop still runs never waits for a review.
    (taskLoop === undefined || taskLoop.state === "ended") &&
    // Only its host decides a Task together: a member reads where it stands.
    !membership &&
    actions.acceptTaskReview !== undefined;
  // A user ends an in-progress or in-review Task by hand, a Loop Task included:
  // its Loop ends with it. The server also rejects Workflow and Triage Tasks,
  // which this view cannot tell apart.
  const canSetTaskStatus =
    isTask &&
    !isArchived &&
    taskConversationId !== undefined &&
    (taskStatus === "active" ||
      taskStatus === "ready_for_review" ||
      taskStatus === "escalated") &&
    typeof taskVersion === "number" &&
    taskVersion > 0 &&
    !membership &&
    actions.setTaskStatus !== undefined;
  // Until the canonical Task catches up, the menu stays open to focus but
  // offers no second change from the version the first one consumed.
  const taskStatusState: TaskDetailsStatusState =
    optimisticTaskStatus !== undefined
      ? "pending"
      : taskStatusError !== undefined &&
          taskStatusError.conversationId === taskConversationId &&
          taskStatusError.status === taskStatus
        ? "failed"
        : "idle";
  const isAcceptingTask =
    acceptingTask !== undefined &&
    acceptingTask.conversationId === taskConversationId &&
    acceptingTask.reviewVersion === taskReviewVersion;
  const threadGroupId = groupId ?? state.conversation?.group_id ?? "";
  const threadWorkspaceId = workspaceId ?? "";
  const latestAssistantMessageId = state.messages.findLast(
    (message) => message.role === "assistant"
  )?.messageId;

  useMarkLoadedTaskReviewSeen({
    conversationId: isTask ? taskConversationId : undefined,
    enabled: surfaceActive,
    groupId: isTask ? state.conversation?.group_id : undefined,
    renderedUpdatedAt: isTask ? state.conversation?.updated_at : undefined,
    workspaceId,
  });

  const routerThreadScope = useRouterThreadScope();
  useMarkHomeRouterRead({
    enabled: variant === "home" && surfaceActive,
    groupId: threadGroupId || undefined,
    latestAssistantMessageId,
    scope: routerThreadScope,
    surfaceRef: routeRef,
  });

  const showHomeStarterControls =
    variant === "home" &&
    state.messages.length === 0 &&
    state.pending.length === 0 &&
    state.assistantDraft === undefined &&
    state.activity === undefined &&
    state.participantStatus?.state !== "active" &&
    state.participantStatus?.state !== "error";

  const anyFailedAttachment = state.draftAttachments.some(
    (attachment) => attachment.status === "failed"
  );
  const hasCanonicalConversation = state.conversation !== undefined;
  const hasLoadedThreadContent =
    state.messages.length > 0 ||
    state.assistantDraft !== undefined ||
    state.pending.length > 0;
  // Non-home views never treat an opening (`idle`) or empty `loading` channel
  // (including station-hosted Tasks whose metadata arrives before their
  // transcript) as an empty ready thread.
  const loadingHistory =
    (!hasCanonicalConversation &&
      (state.status === "loading" ||
        (variant !== "home" && state.status === "idle"))) ||
    (state.status === "loading" && !hasLoadedThreadContent);
  const showLoadingState = loadingHistory && variant !== "home";
  const [delayedLoadingVisible, setDelayedLoadingVisible] = useState(false);
  useEffect(() => {
    if (!showLoadingState) {
      setDelayedLoadingVisible(false);
      return undefined;
    }
    setDelayedLoadingVisible(false);
    return uiClock.after(LOADING_SPINNER_DELAY_MS, () => {
      setDelayedLoadingVisible(true);
    });
  }, [selectedConversationId, showLoadingState]);
  const connecting = !presentation && loadingHistory;
  const showTitleSkeleton = connecting && !resolvedTitle;
  const unboundComposerDisabled =
    isArchived ||
    (!hasCanonicalConversation && composerPresentation?.disabled === true);
  const unboundSubmitDisabled =
    isArchived ||
    (!hasCanonicalConversation && composerPresentation?.submitDisabled === true);
  // Content the server may have lost is worth interrupting for: a persistent
  // toast that dismisses itself once sync recovers. A dropped connection
  // retries by itself, so it is only a quiet status beside the title.
  const syncWarning = surfaceActive ? state.syncWarning : undefined;
  const syncWarningShown = syncWarning === "suspect-empty";
  const refresh = useRef(actions.refresh);
  useLayoutEffect(() => {
    refresh.current = actions.refresh;
  }, [actions.refresh]);
  // Callback changes must not republish a warning the reader already closed.
  useEffect(() => {
    if (!syncWarningShown) return undefined;
    const retrySync = createSyncWarningRetry(
      () => refresh.current(),
      syncWarningToastId
    );
    toast.warning(() => liveMessages.chat_suspect_empty(), {
      actions: [
        { label: () => liveMessages.chat_retry_sync(), onPress: retrySync.onPress },
      ],
      id: syncWarningToastId,
      testId: "chat-sync-warning",
    });
    return () => {
      retrySync.deactivate();
      toast.dismiss(syncWarningToastId);
    };
  }, [syncWarningShown, syncWarningToastId]);
  const syncPausedStatus =
    syncWarning === "stale" ? (
      <output
        aria-label={messages.chat_stale()}
        className="flex shrink-0 items-center gap-xs whitespace-nowrap text-sm text-secondary"
        data-testid="chat-sync-paused"
      >
        <LoadingCircleIcon
          aria-hidden="true"
          className="size-4 motion-safe:animate-spin"
        />
        {variant === "rail" ? null : <span>{messages.chat_stale()}</span>}
      </output>
    ) : null;
  // A browser cannot decode HEIC/HEIF and the runtime cannot read it either,
  // so without a host transcoder the file is turned away with guidance
  // instead of parked in the draft as a failed row.
  const attachFiles = actions.attachFiles;
  const transcodesImages = actions.transcodesImages === true;
  const handleAttachFiles = useMemo(
    () =>
      attachFiles
        ? (files: AttachmentUploadInput[], questionMessageId?: string) => {
            const admitted = transcodesImages
              ? files
              : files.filter((file) => !isTranscodedImageAttachment(file.name));
            if (admitted.length !== files.length) {
              toast.error(messages.chat_heic_unsupported_browser(), {
                id: heicToastId,
                testId: "chat-heic-unsupported",
              });
            }
            if (admitted.length === 0) return;
            if (questionMessageId === undefined) attachFiles(admitted);
            else attachFiles(admitted, questionMessageId);
          }
        : undefined,
    [attachFiles, heicToastId, messages, transcodesImages]
  );
  const optionalSidebarActions = useOptionalChatSidebarActions();
  // Only a Task's own board takes images, and only those its agent made (`whiteboard-contract.md` v4).
  const whiteboardConversationId = whiteboardTaskConversationId(state.conversation);
  // The picture of the last press or context menu: what "Edit in Whiteboard" is about.
  const pressedMediaRef = useRef<ReturnType<typeof pressedMedia>>(null);
  const handleAddToWhiteboard = useCallback(
    async (source: MediaMenuSource, resolvedBlob?: Blob) => {
      if (!whiteboardEnabled) return;
      const resolvedGroupId = groupId ?? stateRef.current.conversation?.group_id;
      const resolvedWorkspaceId =
        workspaceId ?? (membership ? resolvedGroupId : undefined);
      if (
        !resolvedGroupId ||
        !resolvedWorkspaceId ||
        !optionalSidebarActions ||
        !source.fromAgent ||
        !source.attachment
      ) {
        return;
      }

      const isRouterRedirect = !whiteboardConversationId;
      let targetConversationId: string | undefined = whiteboardConversationId;
      let targetGroupId = resolvedGroupId;
      let targetTitle =
        stateRef.current.conversation?.title?.trim() ||
        messages.whiteboard_default_title();

      if (isRouterRedirect) {
        const resolvedTask = resolveRouterMediaTargetTask(
          stateRef.current.messages,
          source.attachment.messageId
        );
        if (!resolvedTask) return;
        targetConversationId = resolvedTask.conversationId;
        targetGroupId = resolvedTask.groupId ?? resolvedGroupId;
        targetTitle = resolvedTask.title?.trim() || messages.whiteboard_default_title();
      }
      if (!targetConversationId) return;

      const blobUuid = source.blobUuid ?? source.attachment.blobUuid ?? null;

      // One board per Task.
      const targetBoardId = defaultConversationBoardId(targetConversationId);
      // For same-page Task media, lift the picture off while the sidebar opens.
      // For Router Chat redirect, navigate straight to the Task page + whiteboard.
      const flightId = isRouterRedirect
        ? undefined
        : whiteboardFly.begin({
            boardKey: whiteboardBoardKey(targetGroupId, targetBoardId),
            mediaKey: `${source.attachment.messageId}:${source.attachment.attachmentIndex}`,
            media: pressedMediaRef.current,
          });
      optionalSidebarActions.openWhiteboard(
        {
          workspaceId: resolvedWorkspaceId,
          groupId: targetGroupId,
          conversationId: targetConversationId,
        },
        {
          boardId: targetBoardId,
          title: targetTitle,
          groupId: targetGroupId,
          conversationId: targetConversationId,
          workspaceId: resolvedWorkspaceId,
        }
      );
      if (isRouterRedirect && router) {
        optionalFloatingRouterActions?.close();
        void router.navigate({
          params: {
            conversationId: targetConversationId,
            groupId: targetGroupId,
            workspaceId: resolvedWorkspaceId,
          },
          to: "/tasks/$workspaceId/$groupId/$conversationId",
        });
      } else if (onOpenPage) {
        onOpenPage();
      }

      if (
        isMediaSourceOnLoadedWhiteboard(
          targetGroupId,
          targetBoardId,
          source.attachment.messageId,
          source.attachment.attachmentIndex,
          blobUuid
        )
      ) {
        const rawMimeType =
          source.attachment.mimeType || resolvedBlob?.type || "image/png";
        const isVideo =
          source.kind === "video" ||
          Boolean(source.video) ||
          rawMimeType.startsWith("video/");
        enqueueIncomingWhiteboardImage({
          id: `focus-${source.attachment.messageId}-${source.attachment.attachmentIndex}-${uiClock.now()}`,
          kind: isVideo ? "video" : "image",
          groupId: targetGroupId,
          conversationId: targetConversationId,
          boardId: targetBoardId,
          title: whiteboardMediaFileStem(source.originalFileName ?? source.fileName),
          asset: {
            file_path: "",
            mime_type: rawMimeType,
            source_conversation_id:
              source.attachment.conversationId ?? targetConversationId,
            source_message_id: source.attachment.messageId,
            source_attachment_index: source.attachment.attachmentIndex,
            ...(blobUuid ? { source_blob_uuid: blobUuid } : {}),
          },
          naturalWidth: 1024,
          naturalHeight: 1024,
          focusExistingOnly: true,
          ...(flightId !== undefined ? { flightId } : {}),
        });
        return;
      }
      const boardClient = createCoreWhiteboardClient(
        callCore,
        membership
          ? {
              scope: "collaborator",
              groupId: targetGroupId,
              taskId: targetConversationId,
            }
          : undefined
      );

      const initialRawMimeType =
        source.attachment?.mimeType || resolvedBlob?.type || "image/png";
      const isVideo =
        source.kind === "video" ||
        Boolean(source.video) ||
        initialRawMimeType.startsWith("video/");

      let filePath = "";
      let blob = resolvedBlob;
      let videoSnapshot: DecodedVideoInfo | null = null;

      try {
        if (source.attachment) {
          if (isVideo) {
            const [pinned, snapshot] = await Promise.all([
              boardClient.pinMessageAttachment(
                targetGroupId,
                source.attachment.conversationId,
                source.attachment.messageId,
                source.attachment.attachmentIndex
              ),
              source.video
                ? captureLoadedVideoSnapshot(source.video).catch(() => null)
                : Promise.resolve(null),
            ]);
            filePath = pinned.path;
            videoSnapshot = snapshot;
          } else {
            const pinned = await boardClient.pinMessageAttachment(
              targetGroupId,
              source.attachment.conversationId,
              source.attachment.messageId,
              source.attachment.attachmentIndex
            );
            filePath = pinned.path;
            if (!blob) {
              const resolved = await source.resolve().catch(() => undefined);
              if (resolved && resolved.size > 0) {
                blob = resolved;
              }
            }
            if (!blob) {
              blob =
                (await boardClient.fetchGroupFileBlob(targetGroupId, filePath)) ??
                undefined;
            }
          }
        } else if (blob) {
          const [uploaded, snapshot] = await Promise.all([
            boardClient.uploadGroupFile(
              targetGroupId,
              blob,
              source.fileName || (isVideo ? "video.mp4" : "image.png")
            ),
            isVideo && source.video
              ? captureLoadedVideoSnapshot(source.video).catch(() => null)
              : Promise.resolve(null),
          ]);
          filePath = uploaded.path;
          videoSnapshot = snapshot;
        }
      } catch {
        whiteboardFly.cancel(flightId);
        toast.error(messages.whiteboard_error_pin());
        return;
      }

      if (!filePath) {
        whiteboardFly.cancel(flightId);
        toast.error(messages.whiteboard_error_pin());
        return;
      }

      const rawMimeType =
        source.attachment?.mimeType || resolvedBlob?.type || blob?.type || "image/png";
      const mimeType = isVideo
        ? inferVideoMimeType(source.fileName || "video.mp4", rawMimeType)
        : blob
          ? await detectBlobImageMime(blob, rawMimeType)
          : rawMimeType;

      let naturalWidth = 1024;
      let naturalHeight = 1024;
      let durationMs = source.durationMs;
      const posterPath = source.posterPath;
      let posterBlob: Blob | undefined;

      if (isVideo) {
        naturalWidth = videoSnapshot?.width ?? 1280;
        naturalHeight = videoSnapshot?.height ?? 720;
        if (durationMs === undefined) {
          durationMs = videoSnapshot?.durationMs ?? 0;
        }
        posterBlob = videoSnapshot?.posterBlob ?? undefined;
      } else {
        const dims = blob
          ? await measureImageBlobDimensions(blob)
          : { width: 1024, height: 1024 };
        naturalWidth = dims.width;
        naturalHeight = dims.height;
      }

      enqueueIncomingWhiteboardImage({
        id: `${filePath}-${uiClock.now()}`,
        kind: isVideo ? "video" : "image",
        groupId: targetGroupId,
        conversationId: targetConversationId,
        boardId: targetBoardId,
        title: whiteboardMediaFileStem(source.originalFileName ?? source.fileName),
        asset: {
          file_path: filePath,
          mime_type: mimeType,
          source_conversation_id:
            source.attachment?.conversationId ?? targetConversationId,
          source_message_id: source.attachment?.messageId ?? null,
          source_attachment_index: source.attachment?.attachmentIndex ?? null,
          ...(blobUuid ? { source_blob_uuid: blobUuid } : {}),
        },
        naturalWidth,
        naturalHeight,
        ...(durationMs !== undefined ? { durationMs } : {}),
        ...(posterPath !== undefined ? { posterPath } : {}),
        ...(posterBlob !== undefined ? { posterBlob } : {}),
        ...(isVideo ? {} : { blob }),
        ...(flightId !== undefined ? { flightId } : {}),
      });

      if (isVideo && !posterPath && posterBlob) {
        const capturedPosterBlob = posterBlob;
        const posterFileName = `${(source.fileName || "video").replace(/\.[^.]+$/, "")}-poster.png`;
        void boardClient
          .uploadGroupFile(targetGroupId, capturedPosterBlob, posterFileName)
          .then((posterUp) => {
            if (!posterUp.path) return;
            patchIncomingVideoPoster({
              groupId: targetGroupId,
              boardId: targetBoardId,
              filePath,
              posterPath: posterUp.path,
              posterBlob: capturedPosterBlob,
            });
          })
          .catch(() => {
            /* Keep video playable with local poster even if upload fails. */
          });
      }
    },
    [
      callCore,
      groupId,
      membership,
      messages,
      onOpenPage,
      optionalFloatingRouterActions,
      optionalSidebarActions,
      router,
      whiteboardConversationId,
      whiteboardEnabled,
      workspaceId,
    ]
  );

  const canOpenMediaInWhiteboard = Boolean(
    whiteboardEnabled &&
    optionalSidebarActions &&
    taskGroupId &&
    (workspaceId || membership)
  );

  const canOpenWhiteboardTarget = useCallback(
    (target: Pick<ThreadWhiteboardMediaCheckTarget, "messageId">): boolean => {
      if (!canOpenMediaInWhiteboard) return false;
      if (whiteboardConversationId) return true;
      return Boolean(
        resolveRouterMediaTargetTask(stateRef.current.messages, target.messageId)
      );
    },
    [canOpenMediaInWhiteboard, whiteboardConversationId]
  );

  const canAddMediaSourceToWhiteboard = useCallback(
    (source: MediaMenuSource): boolean => {
      if (!source.fromAgent || !source.attachment) return false;
      return canOpenWhiteboardTarget({ messageId: source.attachment.messageId });
    },
    [canOpenWhiteboardTarget]
  );

  const handleOpenMediaInWhiteboard = useMemo<
    ThreadWhiteboardOpenFn | undefined
  >(() => {
    if (!canOpenMediaInWhiteboard) return undefined;
    const fn: ThreadWhiteboardOpenFn = (target: ThreadWhiteboardOpenTarget) => {
      void handleAddToWhiteboard({
        fileName: target.fileName,
        fromAgent: true,
        kind: target.kind,
        ...(target.blobUuid ? { blobUuid: target.blobUuid } : {}),
        ...(target.durationMs !== undefined ? { durationMs: target.durationMs } : {}),
        ...(target.posterPath !== undefined ? { posterPath: target.posterPath } : {}),
        ...(target.video ? { video: target.video } : {}),
        attachment: {
          groupId: target.groupId,
          conversationId: target.conversationId,
          messageId: target.messageId,
          attachmentIndex: target.attachmentIndex,
          fileName: target.fileName,
          ...(target.mimeType ? { mimeType: target.mimeType } : {}),
          ...(target.size !== undefined ? { size: target.size } : {}),
          ...(target.blobUuid ? { blobUuid: target.blobUuid } : {}),
        },
        resolve: target.resolve ?? (async () => new Blob()),
      });
    };
    fn.canOpenMedia = (target) => canOpenWhiteboardTarget(target);
    return fn;
  }, [canOpenMediaInWhiteboard, canOpenWhiteboardTarget, handleAddToWhiteboard]);

  const { open: openImageMenu, menu: imageMenu } = useMediaContextMenu(
    handleAttachFiles,
    actions.attachConversationFiles,
    canOpenMediaInWhiteboard ? handleAddToWhiteboard : undefined,
    canOpenMediaInWhiteboard ? canAddMediaSourceToWhiteboard : undefined
  );
  // handleSend only needs the state at click time. Reading it through a ref
  // keeps the callback identity stable across emits, which keeps the memoized
  // Composer from re-rendering on every stream chunk.
  const stateRef = useRef(state);
  const outgoingMotionRef = useRef(outgoingMotion);
  outgoingMotionRef.current = outgoingMotion;
  const outgoingPlaybackRateRef = useRef(outgoingPlaybackRate);
  outgoingPlaybackRateRef.current = outgoingPlaybackRate;
  useEffect(() => {
    stateRef.current = state;
  }, [state]);
  const composerFocusRequest = composerPresentation?.focusRequest;
  useEffect(() => {
    if (!composerFocusRequest) return;
    routeRef.current
      ?.querySelector<HTMLElement>('.comma-chat-composer [role="textbox"]')
      ?.focus({ preventScroll: true });
  }, [composerFocusRequest]);
  const launchOutgoing = useCallback(
    (
      text: string,
      options: {
        attachedTexts?:
          | readonly { readonly source?: string; readonly text: string }[]
          | undefined;
        clientRequestId?: string | undefined;
        consumeDraft?: boolean;
        /** The message's own files, apart from the draft's (staged selections' pictures). */
        files?: { bytes: Uint8Array; name: string; size: number }[];
        onAdmissionRejected?: () => void;
        skills: { location: string }[];
        sourceFrame?: ChatOutgoingLaunch["sourceFrame"];
      }
    ) => {
      // An open reply thread names the target; otherwise a widget reply may.
      // When sending into an open reply thread, the overlay owns the message's
      // entrance, so skip launching a hidden top-layer flight in the transcript.
      const replyThread =
        options.consumeDraft !== false ? replyThreadRef.current : undefined;
      const launchId = nextChatOutgoingLaunchId();
      const currentState = stateRef.current;
      if (text.trim() && !replyThread) {
        const source = options.sourceFrame ?? measureChatComposer(routeRef.current);
        const launch: ChatOutgoingLaunch = {
          expiresAt: uiClock.now() + 4_000 / outgoingPlaybackRateRef.current,
          existingTurnKeys: new Set(
            currentState.messages
              .filter((message) => message.role === "user")
              .map(conversationMessageTurnKey)
          ),
          id: launchId,
          sourceFrame: source,
          // Read only for a launch: it lays out the transcript.
          transcriptAnchor: measureOutgoingTranscriptAnchor(routeRef.current),
          motionConfig: outgoingMotionRef.current,
          playbackRate: outgoingPlaybackRateRef.current,
          text,
        };
        setOutgoingLaunches((current) => [...current, launch].slice(-4));
      }

      let result: unknown;
      const finishAnalytics = actions.tracksSendAnalytics
        ? undefined
        : beginCommaMessageSend(variant);
      const replyToMessageId =
        options.consumeDraft === false
          ? undefined
          : replyThread
            ? replyThreadSendTarget(currentState.messages, replyThread)
            : uiReplyRef.current;
      try {
        result = actions.send(text, {
          skills: options.skills,
          ...(options.attachedTexts?.length
            ? {
                attachedTexts: options.attachedTexts.map((item) => ({
                  ...(item.source ? { source: item.source } : {}),
                  text: item.text,
                })),
              }
            : {}),
          ...(options.clientRequestId
            ? { clientRequestId: options.clientRequestId }
            : {}),
          ...(replyToMessageId ? { replyToMessageId } : {}),
          ...(options.consumeDraft === false ? { consumeDraft: false } : {}),
          ...(options.files?.length ? { files: options.files } : {}),
        });
      } catch (error) {
        finishAnalytics?.("failed", "dispatch", error);
        setOutgoingLaunches((current) =>
          current.filter((candidate) => candidate.id !== launchId)
        );
        throw error;
      }
      // Later replies in the thread answer its newest message.
      if (replyThread?.targetId) {
        setReplyThread((current) =>
          current?.rootId === replyThread.rootId
            ? { ...current, advance: undefined, targetId: undefined, touched: true }
            : current
        );
      }
      const accepted = acceptedSendPromise(result);
      const completion =
        accepted ??
        (result && typeof (result as PromiseLike<unknown>).then === "function"
          ? Promise.resolve(result)
          : undefined);
      if (completion && finishAnalytics) {
        const boundary = accepted ? "runtime" : "server";
        void completion.then(
          () => finishAnalytics("accepted", boundary),
          (error: unknown) => finishAnalytics("failed", boundary, error)
        );
      }
      if (accepted) {
        void accepted.catch(() => {
          setOutgoingLaunches((current) =>
            current.filter((candidate) => candidate.id !== launchId)
          );
          options.onAdmissionRejected?.();
        });
      }
      return result;
    },
    [actions, variant]
  );

  const conversationId = state.conversation?.id;
  const conversationIdRef = useRef(conversationId);
  conversationIdRef.current = conversationId;
  // Where the draft's files upload: a staged video plays from there.
  const draftFiles = useMemo(
    () =>
      threadGroupId && conversationId
        ? { groupId: threadGroupId, conversationId }
        : undefined,
    [conversationId, threadGroupId]
  );

  // Where the Task's Worker runs; a started Task reads as working until it reports.
  const runPlace = state.taskRun?.place;
  const taskStarting = workerStarting({
    inProgress: headerTaskStatus === "in_progress" && taskLoop === undefined,
    messages: state.messages,
    place: runPlace,
    together: togetherRole !== undefined,
  });

  // Reuse settled-turn generation on full chat surfaces.
  const { clear: clearSuggestions, items: suggestionItems } = useChatSuggestions({
    conversationId,
    enabled: !isArchived && (variant === "route" || variant === "home"),
    groupId: threadGroupId || undefined,
    locale,
    state,
    workerStarting: taskStarting,
  });

  // Tasks the agent created in this conversation dock above the composer, on
  // the full chat surfaces only — the rail is too narrow for a second panel.
  const showTaskDock = variant === "route" || variant === "home";
  const revealTurnHandleRef = useRef<
    ((turnKey: string, highlightMessageId?: string) => void) | null
  >(null);
  const revealMessageHandleRef = useRef<((messageId: string) => void) | null>(null);

  // Tasks, routines, and plugins for the composer's "@" panel, as the core
  // keeps them; a Task chat never lists itself. A retained surface the reader
  // does not see follows none of them: showing it again reads them afresh.
  const mentionScope = useMemo(
    () => ({
      // A shared task's "@" names its Worker alone: the account's own Tasks, Routines and files are no one else's.
      enabled: surfaceActive && !togetherRole,
      excludeConversationId: conversationId,
      groupId: threadGroupId || undefined,
      // Home is the Router chat: a model named there starts a Task with it.
      models: variant === "home",
      workspaceId: threadWorkspaceId || undefined,
    }),
    [
      conversationId,
      surfaceActive,
      threadGroupId,
      threadWorkspaceId,
      togetherRole,
      variant,
    ]
  );

  const widgetMode = useMemo<WidgetModeScope>(
    () => ({
      home: homeWorkspaceId !== undefined,
      conversationId,
      enabled: live && !togetherRole && !isArchived,
      onShow:
        router && variant !== "home"
          ? () => void router.navigate({ to: "/" })
          : undefined,
      taskConversationId: isTask ? taskConversationId : undefined,
      taskGroupId: isTask ? threadGroupId || undefined : undefined,
      workspaceId: homeWorkspaceId ?? (threadWorkspaceId || undefined),
    }),
    [
      conversationId,
      homeWorkspaceId,
      isArchived,
      isTask,
      live,
      router,
      taskConversationId,
      threadGroupId,
      threadWorkspaceId,
      togetherRole,
      variant,
    ]
  );

  // Quoted passages are renderer-only draft state, folded into the message
  // text on send. Keeping them out of the channel avoids widening the
  // Main-owned draft epoch for something with no intake or upload lifecycle.
  const uiReplyRef = useRef<string | undefined>(undefined);
  // The thread gathered above the composer for a reply. Sends read it through
  // the ref so the send callback keeps its identity.
  const [replyThread, setReplyThread] = useState<ReplyThreadSelection>();
  const replyThreadRef = useRef(replyThread);
  useEffect(() => {
    replyThreadRef.current = replyThread;
  }, [replyThread]);
  // A widget reply targets its message until the reader empties the draft.
  // Watched without rendering: the view never re-renders for a keystroke.
  useEffect(() => {
    const releaseReplyTarget = () => {
      if (!draftSource.getSnapshot().trim()) uiReplyRef.current = undefined;
    };
    releaseReplyTarget();
    return draftSource.subscribe(releaseReplyTarget);
  }, [draftSource]);
  const focusComposer = useCallback(() => {
    routeRef.current
      ?.querySelector<HTMLElement>('.comma-chat-composer [role="textbox"]')
      ?.focus({ preventScroll: true });
  }, []);
  // Reads the draft when a widget replies, so the context value stays stable
  // and a keystroke does not re-render every widget in the transcript.
  const { setDraft } = actions;
  // What each control of a widget last put in the composer.
  const widgetDraftsRef = useRef(new Map<string, string>());
  const replyFromDynamicUi = useCallback(
    (text: string, messageId: string, asker?: string) => {
      uiReplyRef.current = messageId;
      // Focused first, so the editor leaves the caret after the words it takes.
      focusComposer();
      setDraft(
        withWidgetDraft(
          draftSource.getSnapshot(),
          text,
          asker && widgetDraftsRef.current.get(asker)
        )
      );
      if (asker) widgetDraftsRef.current.set(asker, text);
    },
    [draftSource, focusComposer, setDraft]
  );
  // An app running in this thread writes into its composer; the person sends it.
  const draftFromMiniApp = useCallback(
    (text: string) => {
      const draft = draftSource.getSnapshot();
      setDraft(draft ? `${draft}\n\n${text}` : text);
    },
    [draftSource, setDraft]
  );
  const {
    answerQuestion,
    removeAttachment,
    retryAttachment,
    previewLocalFile: previewQuestionImage,
  } = actions;
  const handleDismissQuestion = useMemo(
    () =>
      answerQuestion
        ? (questionMessageId: string) =>
            answerQuestion({
              choiceIds: [],
              questionMessageId,
              skipped: true,
            })
        : undefined,
    [answerQuestion]
  );
  // A card's images go through the composer's own attach, remove and retry, named by the question.
  const questionCardActions = useMemo<QuestionCardActions | undefined>(
    () =>
      answerQuestion && handleAttachFiles
        ? {
            answer: answerQuestion,
            attach: (questionMessageId, files) =>
              handleAttachFiles(files, questionMessageId),
            removeAttachment: (questionMessageId, attachmentId) =>
              removeAttachment(attachmentId, questionMessageId),
            retryAttachment: (questionMessageId, attachmentId) =>
              retryAttachment(attachmentId, questionMessageId),
            previewLocalFile: previewQuestionImage,
          }
        : undefined,
    [
      answerQuestion,
      handleAttachFiles,
      removeAttachment,
      retryAttachment,
      previewQuestionImage,
    ]
  );
  // Each state update maps the images anew: the cards re-render only when they change.
  const questionAttachmentsKey = JSON.stringify(state.questionAttachments ?? {});
  const questionAttachments = useMemo(
    () => state.questionAttachments ?? {},
    // oxlint-disable-next-line react-hooks/exhaustive-deps -- keyed by value
    [questionAttachmentsKey]
  );
  const [draftQuotes, setDraftQuotes] = useState<ChatDraftQuote[]>([]);
  const draftQuotesRef = useRef(draftQuotes);
  useEffect(() => {
    draftQuotesRef.current = draftQuotes;
  }, [draftQuotes]);
  // A quote belongs to the conversation it was taken from; switching threads
  // must not carry it along. Bail on an empty set so mounting, and binding a
  // freshly created conversation, cost no render.
  useEffect(() => {
    uiReplyRef.current = undefined;
    setReplyThread(undefined);
    setDraftQuotes((current) => (current.length === 0 ? current : []));
  }, [conversationId]);

  // Staging a quote is a reading gesture, so it stays available even while
  // the composer is momentarily blocked on a send in flight.
  const { clear: clearSelectionQuote, selection: liveSelectionQuote } =
    useChatSelectionQuote(routeRef);
  // Typing a reply under the selection moves the page selection into that
  // field, so the passage being replied to is kept here until it is sent or
  // put away.
  const [pinnedSelectionQuote, setPinnedSelectionQuote] =
    useState<typeof liveSelectionQuote>(null);
  const selectionQuote = pinnedSelectionQuote ?? liveSelectionQuote;
  const pinnedSelectionQuoteRef = useRef(pinnedSelectionQuote);
  useEffect(() => {
    pinnedSelectionQuoteRef.current = pinnedSelectionQuote;
  }, [pinnedSelectionQuote]);
  useEffect(() => {
    setPinnedSelectionQuote(null);
  }, [conversationId]);

  const removeDraftQuote = useCallback((id: string) => {
    setDraftQuotes((current) => current.filter((quote) => quote.id !== id));
  }, []);

  // Snippets stay with their conversation, as its draft does: switching away
  // and back finds them. Home stages its Routines' into the same place. Sends
  // read them through refs so the send callback keeps its identity.
  const ownSnippets = useConversationDraftSnippets(conversationId);
  const { items: draftSnippets, setItems: setDraftSnippets } =
    composerPresentation?.snippets ?? ownSnippets;
  const draftSnippetsRef = useRef(draftSnippets);
  const setDraftSnippetsRef = useRef(setDraftSnippets);
  useEffect(() => {
    draftSnippetsRef.current = draftSnippets;
    setDraftSnippetsRef.current = setDraftSnippets;
  }, [draftSnippets, setDraftSnippets]);
  // Selections stay with their conversation as snippets do. The browser sidebar and a screen stage them from beside
  // the conversation: what the person picked there, with what they wrote about it.
  const { items: draftSelections, setItems: setDraftSelections } =
    useConversationDraftSelections(conversationId);
  const draftSelectionsRef = useRef(draftSelections);
  const setDraftSelectionsRef = useRef(setDraftSelections);
  // A selection staged from beside the conversation counts with what this composer has attached.
  useSayFilesBesideSelections(conversationId, () =>
    draftUploadCount(stateRef.current.draftAttachments)
  );
  useEffect(() => {
    draftSelectionsRef.current = draftSelections;
    setDraftSelectionsRef.current = setDraftSelections;
  }, [draftSelections, setDraftSelections]);
  const selectionAttachments = useMemo<AiInputAttachment[]>(
    () =>
      draftSelections.map((selection) => ({
        id: selection.id,
        // A passage staged with no note is named by its own words.
        name:
          selection.about.kind === "whiteboard"
            ? selection.about.title
            : selection.note ||
              (selection.about.kind === "document" ? selection.about.quote : ""),
        onRemove: () =>
          setDraftSelections((current) =>
            current.filter((one) => one.id !== selection.id)
          ),
        type:
          selection.about.kind === "whiteboard"
            ? ("whiteboard" as const)
            : ("selection" as const),
        ...(selection.thumbnail ? { thumbnailSrc: selection.thumbnail } : {}),
      })),
    [draftSelections, setDraftSelections]
  );
  const removeDraftSnippet = useCallback(
    (id: string) =>
      setDraftSnippets((current) => current.filter((snippet) => snippet.id !== id)),
    [setDraftSnippets]
  );
  const pasteDraftSnippet = useCallback(
    (text: string) =>
      setDraftSnippets((current) => [
        ...current,
        createChatDraftSnippet({ kind: "paste", text }),
      ]),
    [setDraftSnippets]
  );
  // "Show in text field" writes the snippet after the draft. Its source still
  // opens on send while the draft keeps the source's URL.
  const [composerFill, setComposerFill] = useState<ComposerDraftFill>();
  // A page beside the conversation, such as a skill's "Try in Chat", writes
  // into the composer; the person finishes the message and sends it.
  const composerDraftRequest = composerPresentation?.draftRequest;
  const playedDraftRequestRef = useRef<ComposerDraftRequest | undefined>(undefined);
  useEffect(() => {
    if (!composerDraftRequest || composerDraftRequest === playedDraftRequestRef.current)
      return;
    playedDraftRequestRef.current = composerDraftRequest;
    const draft = draftSource.getSnapshot();
    const next = draft
      ? `${draft}\n\n${composerDraftRequest.text}`
      : composerDraftRequest.text;
    setDraft(next);
    setComposerFill({ draft: next });
  }, [composerDraftRequest, draftSource, setDraft]);
  const expandedSourceUrlsRef = useRef(new Map<string, Set<string>>());
  const expandDraftSnippet = useCallback(
    (snippet: ChatDraftSnippet) => {
      removeDraftSnippet(snippet.id);
      if (snippet.sourceUrl) {
        const key = conversationIdRef.current ?? "";
        const urls = expandedSourceUrlsRef.current.get(key) ?? new Set<string>();
        urls.add(snippet.sourceUrl);
        expandedSourceUrlsRef.current.set(key, urls);
      }
      const draft = draftSource.getSnapshot();
      const next = draft ? `${draft}\n\n${snippet.text}` : snippet.text;
      setDraft(next);
      setComposerFill({ draft: next });
    },
    [draftSource, removeDraftSnippet, setDraft]
  );

  const finishSelectionQuote = useCallback(() => {
    // Leaving the passage highlighted would keep the bar up and invite a
    // second, duplicate quote of the same text.
    window.getSelection()?.removeAllRanges();
    clearSelectionQuote();
    setPinnedSelectionQuote(null);
  }, [clearSelectionQuote]);

  // What the person has typed in the selection's own field so far.
  const selectionReplyTextRef = useRef("");
  const setSelectionReplyText = useCallback((text: string) => {
    selectionReplyTextRef.current = text;
  }, []);

  const quoteSelection = useCallback(() => {
    const text = selectionQuote?.text.trim();
    if (!text) return;
    setDraftQuotes((current) => [...current, createChatDraftQuote(text)]);
    // A question already typed about the passage goes with it into the
    // composer instead of vanishing with the bar.
    const question = selectionReplyTextRef.current.trim();
    selectionReplyTextRef.current = "";
    if (question) {
      const draft = draftSource.getSnapshot();
      const next = draft ? `${draft}\n\n${question}` : question;
      setDraft(next);
      setComposerFill({ draft: next });
    }
    finishSelectionQuote();
  }, [draftSource, finishSelectionQuote, selectionQuote, setDraft]);

  const selectionReply = useMemo(() => {
    if (!selectionQuote) return undefined;
    return {
      excerpt: selectionQuote.text.trim(),
      onDismiss: () => setPinnedSelectionQuote(null),
      onEngage: () => setPinnedSelectionQuote((current) => current ?? selectionQuote),
      // The reply goes out on its own with the passage as its quote; the main
      // draft and its staged quotes stay as they are.
      onSubmit: (text: string) => {
        const quote = selectionQuote.text.trim();
        const result = launchOutgoing(
          composeMessageWithQuotes(text, quote ? [quote] : []),
          { consumeDraft: false, skills: [] }
        );
        // The card, its passage and the typed reply stay until the runtime
        // takes the send: a refusal (another send still holding the
        // conversation) creates no turn, so nothing else would keep them.
        const accepted =
          acceptedSendPromise(result) ??
          (result && typeof (result as PromiseLike<unknown>).then === "function"
            ? Promise.resolve(result)
            : undefined);
        if (!accepted) {
          finishSelectionQuote();
          return undefined;
        }
        // Only the card this reply came from closes: the reader may have put it
        // away and selected something else while the send was taken.
        const replied = pinnedSelectionQuoteRef.current;
        return accepted.then(() => {
          if (!replied || pinnedSelectionQuoteRef.current === replied) {
            finishSelectionQuote();
          }
        });
      },
      onTextChange: setSelectionReplyText,
      failedLabel: messages.chat_selection_reply_failed(),
      placeholder: messages.chat_selection_reply_placeholder(),
    };
  }, [
    finishSelectionQuote,
    launchOutgoing,
    messages,
    selectionQuote,
    setSelectionReplyText,
  ]);

  useEffect(() => {
    if (!selectionQuote) return undefined;

    const handleKeyDown = (event: KeyboardEvent) => {
      if (event.key !== "l" && event.key !== "L") return;
      if (!(event.metaKey || event.ctrlKey) || event.altKey || event.shiftKey) return;
      event.preventDefault();
      quoteSelection();
    };

    window.addEventListener("keydown", handleKeyDown, true);
    return () => window.removeEventListener("keydown", handleKeyDown, true);
  }, [quoteSelection, selectionQuote]);

  const selectionActions = useMemo<SelectionActionBarAction[]>(
    () => [
      {
        id: "add-to-chat",
        label: messages.chat_add_to_chat(),
        onPress: quoteSelection,
        shortcut: ["\u2318", "L"],
      },
    ],
    [messages, quoteSelection]
  );

  const handleSend = useCallback(
    (
      text: string,
      options: {
        attachedTexts?:
          | readonly { readonly source?: string; readonly text: string }[]
          | undefined;
        clientRequestId?: string;
        targetWidgetId?: string | undefined;
        skills: { location: string }[];
      }
    ) => {
      // A message takes its composer's files and its selections' together. With more than that nothing goes, and
      // all of it stays for the person to take some off: the core would leave the files over the limit out unsaid.
      if (
        draftSelectionsRef.current.length > 0 &&
        !selectionsFit(
          draftSelectionsRef.current,
          draftUploadCount(stateRef.current.draftAttachments)
        )
      ) {
        toast.warning(messages.chat_attachments_over(), {
          id: "comma-chat-attachments-over",
        });
        if (options.clientRequestId) throw new Error(messages.chat_attachments_over());
        return undefined;
      }
      const submittedConversationId = conversationIdRef.current;
      const submittedQuotes = draftQuotesRef.current;
      const submittedQuoteIds = new Set(submittedQuotes.map((quote) => quote.id));
      const restoreSubmittedQuotes = () => {
        if (
          submittedQuotes.length === 0 ||
          conversationIdRef.current !== submittedConversationId
        ) {
          return;
        }
        setDraftQuotes((current) => {
          const currentIds = new Set(current.map((quote) => quote.id));
          const missing = submittedQuotes.filter((quote) => !currentIds.has(quote.id));
          return missing.length === 0 ? current : [...missing, ...current];
        });
      };
      const submittedSnippets = draftSnippetsRef.current;
      const setSnippets = setDraftSnippetsRef.current;
      const submittedSnippetIds = new Set(
        submittedSnippets.map((snippet) => snippet.id)
      );
      const restoreSubmittedSnippets = () => {
        if (submittedSnippets.length === 0) return;
        setSnippets((current) => {
          const currentIds = new Set(current.map((snippet) => snippet.id));
          const missing = submittedSnippets.filter(
            (snippet) => !currentIds.has(snippet.id)
          );
          return missing.length === 0 ? current : [...missing, ...current];
        });
      };
      // The items the sent snippets are about open beside the conversation.
      const expandedKey = submittedConversationId ?? "";
      const expandedSourceUrls = expandedSourceUrlsRef.current.get(expandedKey);
      expandedSourceUrlsRef.current.delete(expandedKey);
      const stagedSelections = draftSelectionsRef.current;
      // With the message go the documents the person edited: each one's saved version, where it is of the document's
      // newest version here and no message has carried it. They have no tile, so they go only where the message has
      // room for them beside what the person attached; otherwise they wait for the next message.
      const carriedVersions = documentVersionsToCarry(
        submittedConversationId,
        stateRef.current.messages
      );
      const submittedSelections = selectionsFit(
        [...stagedSelections, ...carriedVersions],
        draftUploadCount(stateRef.current.draftAttachments)
      )
        ? [...stagedSelections, ...carriedVersions]
        : stagedSelections;
      const setSelections = setDraftSelectionsRef.current;
      const submittedSelectionIds = new Set(
        submittedSelections.map((selection) => selection.id)
      );
      /** Says the person's versions of documents went with the message, or did not after all. */
      const markVersionsSent = (sent: boolean) => {
        for (const { about } of submittedSelections)
          if (about.kind === "document-version")
            savedDocumentEdits.markSent(about.reference, sent);
      };
      const restoreSubmittedSelections = () => {
        if (submittedSelections.length === 0) return;
        markVersionsSent(false);
        setSelections((current) => {
          const currentIds = new Set(current.map((selection) => selection.id));
          const missing = stagedSelections.filter(
            (selection) => !currentIds.has(selection.id)
          );
          return missing.length === 0 ? current : [...missing, ...current];
        });
      };
      const restoreSubmitted = () => {
        restoreSubmittedQuotes();
        restoreSubmittedSnippets();
        restoreSubmittedSelections();
        if (expandedSourceUrls) {
          expandedSourceUrlsRef.current.set(expandedKey, expandedSourceUrls);
        }
      };
      // Folded in before the handoff so a send that is nothing but a quoted
      // passage or a snippet still carries text.
      // (the selections go last: what the agent reads of a picked element ends the message's text)
      const quoted = composeMessageWithSelections(
        composeMessageWithQuotes(
          composeMessageWithAttachedTexts(
            composeMessageWithSnippets(text, submittedSnippets),
            snippetAttachedTexts(submittedSnippets)
          ),
          submittedQuotes.map((quote) => quote.text)
        ),
        submittedSelections
      );
      if (submittedSelections.length > 0) {
        const sentAtMs = uiClock.now();
        const convIdForWb = stateRef.current.conversation?.id ?? conversationId;
        if (convIdForWb) {
          for (const sel of submittedSelections) {
            if (sel.about.kind === "whiteboard") {
              recordWhiteboardSendToChat(
                convIdForWb,
                sel.about.boardId,
                sel.about.nodeId,
                sentAtMs
              );
            }
          }
        }
        noteSelectionsSent(submittedSelectionIds);
        markVersionsSent(true);
        setSelections((current) =>
          current.filter((selection) => !submittedSelectionIds.has(selection.id))
        );
      }
      if (submittedQuotes.length > 0) {
        setDraftQuotes((current) =>
          current.filter((quote) => !submittedQuoteIds.has(quote.id))
        );
      }
      if (submittedSnippets.length > 0) {
        setSnippets((current) =>
          current.filter((snippet) => !submittedSnippetIds.has(snippet.id))
        );
      }

      let result: unknown;
      try {
        result = launchOutgoing(quoted, {
          attachedTexts: options.attachedTexts,
          clientRequestId: options.clientRequestId,
          files: selectionFiles(submittedSelections),
          onAdmissionRejected: restoreSubmitted,
          skills: options.skills,
        });
      } catch (error) {
        restoreSubmitted();
        throw error;
      }
      const sourceUrls = new Set([
        ...submittedSnippets.flatMap((snippet) =>
          snippet.sourceUrl ? [snippet.sourceUrl] : []
        ),
        ...[...(expandedSourceUrls ?? [])].filter((url) => text.includes(url)),
      ]);
      if (sourceUrls.size > 0 && onOpenInCommaBrowser) {
        const openSources = () => {
          for (const url of sourceUrls) onOpenInCommaBrowser(url);
        };
        // A send the runtime may still refuse opens them once it is accepted.
        const accepted = acceptedSendPromise(result);
        if (accepted) void accepted.then(openSources, () => undefined);
        else openSources();
      }
      return result;
    },
    [conversationId, launchOutgoing, messages, onOpenInCommaBrowser]
  );

  const handleSelectSuggestion = useCallback(
    (suggestion: ChatSuggestion) => {
      clearSuggestions();
      return launchOutgoing(suggestion.prompt, {
        consumeDraft: false,
        skills: [],
      });
    },
    [clearSuggestions, launchOutgoing]
  );

  const handleAcceptTask = useCallback(async () => {
    if (!canAcceptTask || !actions.acceptTaskReview || !taskConversationId) return;
    const request = {
      conversationId: taskConversationId,
      reviewVersion: taskReviewVersion,
    };
    setAcceptingTask(request);
    setAcceptTaskError(undefined);
    try {
      await actions.acceptTaskReview(taskReviewVersion);
    } catch {
      setAcceptTaskError(request);
      setAcceptingTask((current) =>
        current?.conversationId === request.conversationId &&
        current.reviewVersion === request.reviewVersion
          ? undefined
          : current
      );
    }
  }, [actions, canAcceptTask, taskConversationId, taskReviewVersion]);

  const stageTaskStatus = useStageTaskStatus();
  const handleSetTaskStatus = useCallback(
    async (status: ManualTaskStatus) => {
      if (
        !canSetTaskStatus ||
        optimisticTaskStatus !== undefined ||
        !actions.setTaskStatus ||
        taskConversationId === undefined ||
        typeof taskVersion !== "number"
      ) {
        return;
      }
      const request = {
        conversationId: taskConversationId,
        settled: false,
        status,
        version: taskVersion,
      };
      setSettingTaskStatus(request);
      setTaskStatusError(undefined);
      // Lists that read the projected Inbox show the choice at once too.
      const listStage = stageTaskStatus({
        conversationId: taskConversationId,
        groupId: threadGroupId,
        status,
        version: taskVersion,
      });
      try {
        await actions.setTaskStatus(status, taskVersion);
        listStage.confirm();
        // Keep showing the chosen status until the canonical Task catches up,
        // so the pill never flashes back to the old status.
        setSettingTaskStatus((current) =>
          current === request ? { ...request, settled: true } : current
        );
        return true;
      } catch {
        listStage.rollback();
        setSettingTaskStatus((current) => (current === request ? undefined : current));
        setTaskStatusError({ conversationId: taskConversationId, status: taskStatus });
        return false;
      }
    },
    [
      actions,
      canSetTaskStatus,
      optimisticTaskStatus,
      stageTaskStatus,
      taskConversationId,
      taskStatus,
      taskVersion,
      threadGroupId,
    ]
  );

  const finishOutgoingLaunch = useCallback((launchId: number) => {
    setOutgoingLaunches((current) =>
      current.filter((candidate) => candidate.id !== launchId)
    );
  }, []);

  // Hover previews for every external message link: a rich card where the
  // server can read the link, the generic destination tile otherwise. Keyed on
  // [live, workspaceId] only: every MarkdownStream link node subscribes to this
  // context, so a new decorator identity per render would re-render every link
  // on every emit (PR #857 identity contract) — memoize hard.
  const linkDecorator = useMemo<MarkdownStreamLinkDecorator | undefined>(() => {
    if (!live || !threadWorkspaceId) return undefined;
    return ({ anchor, href }) => (
      <ChatLinkHoverCard anchor={anchor} href={href} workspaceId={threadWorkspaceId} />
    );
  }, [live, threadWorkspaceId]);

  // Only a canonical message can be answered, and only where the reader can send.
  const canReply = !isArchived && !unboundComposerDisabled;
  // Files dropped anywhere on the conversation, not only on the composer, are
  // attached to the draft; while they are dragged over it, the composer shows
  // its drop overlay.
  const dropFiles = useMemo(
    () =>
      handleAttachFiles && canReply
        ? (transfer: DataTransfer) =>
            attachTransferredFiles(transfer, handleAttachFiles)
        : undefined,
    [canReply, handleAttachFiles]
  );
  const conversationDrop = useFileDrop(dropFiles);
  const resolveReplyTarget = useCallback(
    (article: HTMLElement): ReplyThreadSelection | null => {
      const messageId = article.dataset.messageId;
      if (!messageId || messageId === state.assistantDraft?.draftId) return null;
      const message = state.messages.find((item) => item.messageId === messageId);
      if (canReplyTo(message)) {
        return { rootId: threadRootOf(message), targetId: messageId };
      }
      // An older thread member loaded only for the open thread.
      const open = replyThreadRef.current;
      if (open && !message && article.closest(".comma-chat-reply-thread")) {
        return { rootId: open.rootId, targetId: messageId };
      }
      return null;
    },
    [state.assistantDraft?.draftId, state.messages]
  );
  // In the Router chat a thread opens beside it (Home) or in Home (the floating Router), not over the transcript.
  const routerThreadHost = useRouterThreadHost();
  const threadHost = variant === "home" && !isTask ? routerThreadHost : undefined;
  const threadHostRef = useRef(threadHost);
  useEffect(() => {
    threadHostRef.current = threadHost;
  }, [threadHost]);
  const openReplyThread = useCallback(
    (target: ReplyThreadSelection) => {
      const host = threadHostRef.current;
      if (host) {
        host.open(target.rootId, {
          intent: "reply",
          ...(target.targetId !== target.rootId ? { messageId: target.targetId } : {}),
        });
        return;
      }
      setReplyThread(target);
      focusComposer();
    },
    [focusComposer]
  );
  // A Task row opened from the dock brings its announcement's thread up too,
  // so the reader sees what the Task came from beside the Task itself.
  const openMessageReplyThread = useCallback(
    (messageId: string, options?: ChatTaskDockReplyOptions) => {
      if (!canReply) return undefined;
      const host = threadHostRef.current;
      const message = stateRef.current.messages.find(
        (item) => item.messageId === messageId
      );
      if (!canReplyTo(message)) {
        if (!host?.folded) return undefined;
        // A pending card raised by a folded thread's latest reply is not in the main chat's messages:
        // only open when the reply matches a folded root's exact `lastReplyMessageId` (never guess).
        const matchedByLastReply = stateRef.current.messages.find(
          (item) => item.threadSummary?.lastReplyMessageId === messageId
        );
        const foldedRootId = matchedByLastReply?.threadSummary?.rootMessageId;
        if (!foldedRootId) return undefined;
        host.open(foldedRootId, { intent: "browse", messageId });
        return foldedRootId;
      }
      const rootId = threadRootOf(message);
      if (host) {
        // A card the dock names opens its thread to be read first: M and K go on from it.
        host.open(rootId, { intent: "browse" });
        return rootId;
      }
      openReplyThread({
        advance: options?.advance,
        progress: options?.progress,
        rootId,
        targetId: messageId,
      });
      return rootId;
    },
    [canReply, openReplyThread]
  );
  const closeReplyThread = useCallback(() => {
    if (threadHostRef.current) threadHostRef.current.close();
    else setReplyThread(undefined);
  }, []);
  // A card run in the thread sidebar moves on only after the reader acted inside the thread.
  const hostRootId = threadHost?.request?.rootMessageId;
  const hostSeq = threadHost?.request?.seq;
  const hostSlot = threadHost?.slot;
  const [hostTouched, setHostTouched] = useState<number>();
  useEffect(() => {
    if (!hostSlot || hostSeq === undefined) return undefined;
    const touch = () => setHostTouched(hostSeq);
    hostSlot.addEventListener("pointerdown", touch, true);
    hostSlot.addEventListener("keydown", touch, true);
    return () => {
      hostSlot.removeEventListener("pointerdown", touch, true);
      hostSlot.removeEventListener("keydown", touch, true);
    };
  }, [hostSeq, hostSlot]);
  // The thread bars under the Router chat's roots: only in a Router chat with a thread host, never in a Task.
  const streamingRootId = state.assistantDraft?.threadRootMessageId;
  // While Router replies are folded out of the main chat, a draft streaming into a thread belongs in that thread's
  // sidebar (and its root's thread bar), not at the bottom of the main transcript.
  const visibleAssistantDraft =
    threadHost?.folded && streamingRootId ? undefined : state.assistantDraft;
  const threadBar = useMemo(
    () => (threadHost ? { host: threadHost, streamingRootId } : undefined),
    [streamingRootId, threadHost]
  );
  const previewLocalFileForThread = actions.previewLocalFile;
  const threadRowProps = useMemo(
    () => ({
      ...(onOpenConversationRef ? { onOpenConversationRef } : {}),
      ...(previewLocalFileForThread
        ? { onPreviewLocalFile: previewLocalFileForThread }
        : {}),
    }),
    [onOpenConversationRef, previewLocalFileForThread]
  );
  // Stepping to a thread marks its root in the chat and brings it into view if it is there.
  const revealThreadRoot = useCallback((rootMessageId: string) => {
    const row = routeRef.current?.querySelector<HTMLElement>(
      `.comma-chat-scroll-viewport article[data-message-id="${CSS.escape(rootMessageId)}"]`
    );
    row?.scrollIntoView({
      behavior: isReducedMotionEnabled() ? "auto" : "smooth",
      block: "nearest",
    });
  }, []);
  useLayoutEffect(() => {
    if (!hostRootId) return undefined;
    const row = routeRef.current?.querySelector<HTMLElement>(
      `.comma-chat-scroll-viewport article[data-message-id="${CSS.escape(hostRootId)}"]`
    );
    if (!row) return undefined;
    row.dataset.threadActive = "true";
    return () => {
      delete row.dataset.threadActive;
    };
  }, [hostRootId, state.messages]);
  const replyThreadOpen = replyThread !== undefined;
  useEffect(() => {
    if (!replyThreadOpen || !surfaceActive) return;
    const handleKeyDown = (event: KeyboardEvent) => {
      if (event.key !== "Escape" || event.defaultPrevented || isImeKeyEvent(event))
        return;
      const route = routeRef.current;
      const targetRoute =
        event.target instanceof Element
          ? event.target.closest(".comma-chat-route")
          : null;
      if (targetRoute && route && targetRoute !== route) return;
      if (
        !targetRoute &&
        route &&
        !route.closest('[data-testid="floating-router-window"]') &&
        document.querySelector(
          '[data-testid="floating-router-window"][data-open="true"]'
        )
      ) {
        return;
      }
      event.preventDefault();
      closeReplyThread();
    };
    window.addEventListener("keydown", handleKeyDown);
    return () => window.removeEventListener("keydown", handleKeyDown);
  }, [closeReplyThread, replyThreadOpen, surfaceActive]);
  // A card run moves on only after the reader acted in its thread, not when
  // the card expires or is answered elsewhere while the thread is open.
  const replyThreadTouched = replyThread?.touched === true;
  useEffect(() => {
    const route = routeRef.current;
    if (!replyThreadOpen || replyThreadTouched || !route) return;
    const touch = (event: Event) => {
      const target = event.target;
      if (
        !(target instanceof Element) ||
        !target.closest(".comma-chat-reply-thread, .comma-chat-composer")
      )
        return;
      setReplyThread((current) =>
        current && !current.touched ? { ...current, touched: true } : current
      );
    };
    route.addEventListener("pointerdown", touch, true);
    route.addEventListener("keydown", touch, true);
    return () => {
      route.removeEventListener("pointerdown", touch, true);
      route.removeEventListener("keydown", touch, true);
    };
  }, [replyThreadOpen, replyThreadTouched]);

  const { record: recordProactiveInteraction, recordLinkClick } = useProactiveReceipts({
    conversationId: state.conversation?.id ?? conversationId,
    groupId: threadGroupId,
    live,
    messages: state.messages,
  });

  const longPress = useTouchLongPressMenu();
  const handleClickCapture = useCallback(
    (event: ReactMouseEvent<HTMLElement>) => {
      longPress.onClickCapture(event);
      pressedMediaRef.current = pressedMedia(event.target) ?? pressedMediaRef.current;
      if (event.defaultPrevented) return;
      recordLinkClick(event);
      if (!onOpenInCommaBrowser) return;
      const systemFileUrl = resolveSystemFileLinkFromEventTarget(
        event.target,
        event.currentTarget
      );
      if (systemFileUrl) {
        event.preventDefault();
        onOpenInCommaBrowser(systemFileUrl);
        return;
      }
      const url = resolveHttpLinkFromEventTarget(event.target, event.currentTarget);
      if (!url) return;
      try {
        if (new URL(url).origin === window.location.origin) return;
      } catch {
        return;
      }
      event.preventDefault();
      onOpenInCommaBrowser(url);
    },
    [longPress, onOpenInCommaBrowser, recordLinkClick]
  );

  const handleContextMenuCapture = useCallback(
    (event: ReactMouseEvent<HTMLElement>) => {
      longPress.onContextMenuCapture();
      pressedMediaRef.current = pressedMedia(event.target) ?? pressedMediaRef.current;
      if (event.target instanceof Element) {
        if (event.target.closest('[data-media-context-menu="true"]')) return;
        const media = event.target.closest("img, video");
        if (media instanceof HTMLImageElement || media instanceof HTMLVideoElement) {
          openImageMenu(event, mediaElementSource(media));
          return;
        }
      }
      const article = resolveChatMessageArticleFromEventTarget(
        event.target,
        event.currentTarget
      );
      if (!article) return;

      const url = resolveHttpLinkFromEventTarget(event.target, article);
      if (url) {
        try {
          if (new URL(url).origin === window.location.origin) return;
        } catch {
          return;
        }
        event.preventDefault();
        linkMenuUrlRef.current = url;
        linkMenuMessageIdRef.current = article.dataset.messageId;
        linkMenuMessageTextRef.current = resolveChatMessageText(
          article,
          state.messages,
          state.assistantDraft
        );
        setCopyMenuOpen(false);
        openLinkMenuAtPointer(
          event.currentTarget,
          event.clientX,
          event.clientY,
          event.target instanceof Element ? event.target : event.currentTarget
        );
        return;
      }

      if (isInteractiveChatMessageTarget(event.target, article)) return;

      const copyText = resolveChatMessageCopyText(
        article,
        state.messages,
        state.assistantDraft
      );
      const replyTarget = canReply ? resolveReplyTarget(article) : null;
      const sharePayload = resolveChatMessageSelectionShare(article);
      if (!copyText && !replyTarget && !sharePayload) return;

      event.preventDefault();
      copyMenuTextRef.current = copyText;
      replyMenuTargetRef.current = replyTarget;
      shareMenuPayloadRef.current = sharePayload;
      setLinkMenuOpen(false);
      openCopyMenuAtPointer(
        event.currentTarget,
        event.clientX,
        event.clientY,
        event.target instanceof Element ? event.target : event.currentTarget
      );
    },
    [
      canReply,
      longPress,
      openImageMenu,
      openCopyMenuAtPointer,
      openLinkMenuAtPointer,
      resolveReplyTarget,
      setCopyMenuOpen,
      setLinkMenuOpen,
      state.assistantDraft,
      state.messages,
    ]
  );

  // Widget frames keep their events, so a right-click on a widget link arrives
  // as a request with viewport coordinates instead of a contextmenu event.
  const handleDynamicUiLinkMenu = useCallback(
    (url: string, clientX: number, clientY: number, frame: HTMLIFrameElement) => {
      const route = routeRef.current;
      if (!route) return;
      const article = resolveChatMessageArticleFromEventTarget(frame, route);
      if (!article) return;
      linkMenuUrlRef.current = url;
      linkMenuMessageIdRef.current = article.dataset.messageId;
      linkMenuMessageTextRef.current = resolveChatMessageText(
        article,
        state.messages,
        state.assistantDraft
      );
      setCopyMenuOpen(false);
      openLinkMenuAtPointer(route, clientX, clientY, frame);
    },
    [openLinkMenuAtPointer, setCopyMenuOpen, state.assistantDraft, state.messages]
  );

  const handleLinkMenuAction = useCallback(
    (action: LinkContextMenuAction) => {
      const url = linkMenuUrlRef.current;
      if (action === "copy-message") {
        const messageText = linkMenuMessageTextRef.current;
        if (messageText)
          void copyWithFeedback(() => copyTextToClipboard(messageText), messages, {
            copied: messages.copy_message_title(),
            copiedDetail: messages.copy_message_detail(),
          });
        return;
      }
      if (!url) return;

      const messageId = linkMenuMessageIdRef.current;
      if (
        messageId &&
        isExternalUrl(url) &&
        (action === "open-external-browser" ||
          (action === "open-in-comma" && onOpenInCommaBrowser))
      )
        recordProactiveInteraction(messageId, "link_opened");
      if (action === "open-external-browser") {
        void openUrlInExternalBrowser(url);
        return;
      }
      if (action === "open-in-comma") {
        onOpenInCommaBrowser?.(url);
        return;
      }
      void copyWithFeedback(() => copyTextToClipboard(url), messages);
    },
    [onOpenInCommaBrowser, messages, recordProactiveInteraction]
  );

  const handleCopyMenuAction = useCallback(
    (action: CopyContextMenuAction) => {
      if (action === "reply") {
        const target = replyMenuTargetRef.current;
        if (target) openReplyThread(target);
        return;
      }
      if (action === "forward") {
        const sharePayload = shareMenuPayloadRef.current;
        if (sharePayload) {
          if (exceedsShareCardLimit(sharePayload.selectedText)) {
            toast.warning(
              messages.chat_share_image_too_long({
                max: MAX_SHARE_CHARS.toLocaleString(locale),
              }),
              {
                id: "share-image-too-long",
                testId: "share-image-too-long",
              }
            );
            return;
          }
          finishSelectionQuote();
          setShareImageState({ isOpen: true, payload: sharePayload });
        }
        return;
      }
      const text = copyMenuTextRef.current;
      if (text) void copyWithFeedback(() => copyTextToClipboard(text), messages);
    },
    [finishSelectionQuote, locale, openReplyThread, messages]
  );

  const handleLinkMenuOpenChange = useCallback(
    (open: boolean) => {
      const changed = setLinkMenuOpen(open);
      if (!open && changed) {
        linkMenuUrlRef.current = null;
        linkMenuMessageTextRef.current = "";
        linkMenuMessageIdRef.current = undefined;
      }
    },
    [setLinkMenuOpen]
  );

  // A press inside a widget frame never reaches this document, so React Aria
  // cannot treat it as an outside interaction. The window losing focus to the
  // frame closes the menu instead.
  useEffect(() => {
    if (!isLinkMenuOpen) return;
    const close = () => handleLinkMenuOpenChange(false);
    window.addEventListener("blur", close);
    return () => window.removeEventListener("blur", close);
  }, [handleLinkMenuOpenChange, isLinkMenuOpen]);

  const handleCopyMenuOpenChange = useCallback(
    (open: boolean) => {
      const changed = setCopyMenuOpen(open);
      if (!open && changed) {
        copyMenuTextRef.current = "";
        replyMenuTargetRef.current = null;
        shareMenuPayloadRef.current = null;
      }
    },
    [setCopyMenuOpen]
  );

  // The menus stay mounted while the conversation streams; their props keep
  // their identity, so the memoized menus do not render with each chunk.
  const linkMenuDisabledActions = useMemo(
    () => ({ openInComma: !onOpenInCommaBrowser }),
    [onOpenInCommaBrowser]
  );
  const linkMenuLabels = useMemo(
    () => ({
      ariaLabel: messages.chat_link_menu(),
      copyLink: messages.chat_copy_link(),
      copyMessage: messages.chat_copy_message(),
      openInComma: messages.chat_open_in_comma(),
      openInExternalBrowser: messages.chat_open_in_external_browser(),
    }),
    [messages]
  );
  // What the copy menu offers is read when it opens: the press that opens it
  // writes the text and the reply target first.
  const copyMenuDisabledActions = useMemo(
    () => ({ copy: !copyMenuTextRef.current }),
    // oxlint-disable-next-line react-hooks/exhaustive-deps -- re-read on open
    [isCopyMenuOpen]
  );
  const copyMenuLabels = useMemo(
    () => ({
      ariaLabel: messages.chat_text_menu(),
      copy: messages.common_copy(),
      forward: shareMenuPayloadRef.current
        ? messages.chat_forward_share_image()
        : undefined,
      reply: replyMenuTargetRef.current ? messages.chat_reply() : undefined,
    }),
    // oxlint-disable-next-line react-hooks/exhaustive-deps -- re-read on open
    [isCopyMenuOpen, messages]
  );

  const actionsMemo = useMemo(
    () => ({
      discard: actions.discard,
      retry: actions.retry,
    }),
    [actions.discard, actions.retry]
  );

  // Slot elements handed to the memoized ConversationThread must keep their
  // identity across unrelated emits, or the memo boundary never holds.
  const showAcceptTaskError =
    acceptTaskError !== undefined &&
    acceptTaskError.conversationId === taskConversationId &&
    acceptTaskError.reviewVersion === taskReviewVersion;
  // After an accept the card leaves the way the panel's Done does: it stays
  // for its exit instead of vanishing. Keyed by Task, so switching Tasks
  // never shows the last one's card on its way out.
  const reviewLeavingId = useLeaving(
    canAcceptTask ? taskConversationId : undefined,
    stateSwapExitMs
  );
  const reviewLeaving =
    !canAcceptTask &&
    reviewLeavingId !== undefined &&
    reviewLeavingId === taskConversationId;
  const taskReviewAction = useMemo(
    () =>
      canAcceptTask || reviewLeaving ? (
        <div
          className="comma-task-review-action comma-status-swap-exit"
          data-leaving={reviewLeaving ? "true" : undefined}
          data-testid="task-review-action"
        >
          <div className="comma-task-review-copy">
            <span className="comma-task-review-label">{messages.chat_task()}</span>
            <span className="comma-task-review-title">
              {messages.tasks_review_prompt()}
            </span>
          </div>
          <Button
            hierarchy="secondary-gray"
            isDisabled={isAcceptingTask || reviewLeaving}
            onPress={handleAcceptTask}
            size="medium"
          >
            {isAcceptingTask
              ? messages.tasks_accepting_result()
              : messages.tasks_accept_result()}
          </Button>
          {showAcceptTaskError ? (
            <p className="comma-task-review-feedback" role="alert">
              {messages.tasks_accept_result_failed()}
            </p>
          ) : null}
        </div>
      ) : null,
    [
      canAcceptTask,
      handleAcceptTask,
      isAcceptingTask,
      messages,
      reviewLeaving,
      showAcceptTaskError,
    ]
  );
  // The details panel lives on the Task route (Tasks & Inbox) and in the chat
  // sidebar (rail): docked at the trailing edge out of flow while wide (with a
  // header toggle to collapse/expand), or folded into a header popover when
  // narrow. Home keeps the header status badge instead.
  const showTaskPanel =
    isTask && (variant === "route" || variant === "rail") && presentation !== undefined;
  const taskPanelId = useId();
  const taskPanelFold = useTaskPanelFold(routeRef, showTaskPanel, { overlay: true });
  const taskActivity = useTaskActivity(showTaskPanel ? state.taskActivity : undefined);
  // The Activity reads the Task's whole history; the transcript holds only its latest messages.
  const { readTaskActivity } = actions;
  const readEarlierActivity = useMemo(
    () =>
      readTaskActivity
        ? () => void Promise.resolve(readTaskActivity()).catch(() => undefined)
        : undefined,
    [readTaskActivity]
  );
  // Only a Task whose first message the transcript does not hold has more to read.
  const taskHasEarlier =
    showTaskPanel && state.status === "ready" && state.history?.hasOlder === true;
  useEffect(() => {
    if (taskHasEarlier) readEarlierActivity?.();
  }, [readEarlierActivity, taskHasEarlier]);
  const revealActivityStep = useCallback(
    (messageId: string) => revealMessageHandleRef.current?.(messageId),
    []
  );
  // The model picker for a Task: opened from its panel's Environment, or from the notice that its model cannot start.
  const [switchingRun, setSwitchingRun] = useState(false);
  const canSwitchRun =
    isTask &&
    hasCanonicalConversation &&
    actions.setTaskRun !== undefined &&
    !!threadWorkspaceId &&
    // A coding Task's Session holds the checkout on its sandbox: it is not switched. A sandbox Task without a
    // repository switches its model on its sandbox.
    !(
      state.taskRun?.place.kind === "sandbox" && state.taskRun.place.repo !== undefined
    ) &&
    // Nor one the core says cannot switch (a Task a station hosts switches its model alone: `move`).
    !state.unsupported?.includes("run") &&
    // Nor a Task together: it runs on Comma's own servers and model, never on its host's machine or account, since its
    // members can have its Worker act.
    !togetherRole &&
    // Multi-session Tasks configure models per worker session; v1 does not offer single-model switching.
    (state.workerSessions?.length ?? 0) <= 1;
  useEffect(() => {
    if (!canSwitchRun && switchingRun) {
      setSwitchingRun(false);
    }
  }, [canSwitchRun, switchingRun]);
  const workerSessionIdentityKey =
    state.workerSessions &&
    (state.workerSessions.length > 1 ||
      state.workerSessions.some((session) => !session.isPrimary))
      ? state.workerSessions
          .map(
            (session) =>
              `${session.participantId}\0${session.slot}\0${session.label}\0${session.isPrimary ? 1 : 0}\0${session.runtime ?? ""}\0${session.model ?? ""}`
          )
          .join("\n")
      : "";
  const threadWorkerSessions = useMemo(
    () =>
      workerSessionIdentityKey && state.workerSessions
        ? state.workerSessions.map(
            ({ participantId, slot, label, isPrimary, runtime, model }) => ({
              participantId,
              slot,
              label,
              isPrimary,
              runtime,
              model,
            })
          )
        : undefined,
    // Intentionally keyed on identity fields only so status/updatedAt updates never re-render transcript rows.
    // eslint-disable-next-line react-hooks/exhaustive-deps
    [workerSessionIdentityKey]
  );
  const openRunSwitch = useMemo(
    () => (canSwitchRun ? () => setSwitchingRun(true) : undefined),
    [canSwitchRun]
  );
  // A Task's chat draws its `task_run_blocked` message as a card that switches the model in place.
  const taskRunSwitch = useMemo(
    () =>
      canSwitchRun && actions.setTaskRun
        ? {
            blockedMessageId: state.taskRunBlocked?.messageId,
            run: state.taskRun,
            switchRun: actions.setTaskRun,
            workspaceId: threadWorkspaceId,
          }
        : undefined,
    [
      actions.setTaskRun,
      canSwitchRun,
      state.taskRun,
      state.taskRunBlocked,
      threadWorkspaceId,
    ]
  );
  const stationUpdateDeviceId =
    isTask && state.taskRun?.place.kind === "station" && threadWorkspaceId
      ? state.taskRun.place.deviceId
      : undefined;
  const routerOnboardingConfig = useMemo(
    () =>
      !isTask && workspaceId
        ? {
            onOpenPlugins: () => {
              openSettings("plugins");
            },
            onSendPrompt: (prompt: string) => {
              handleSend(prompt, { skills: [] });
            },
            workspaceId,
          }
        : undefined,
    [handleSend, isTask, openSettings, workspaceId]
  );

  const errorParticipants = (
    state.participantStatuses ??
    (state.participantStatus ? [state.participantStatus] : [])
  ).filter((status) => status.state === "error");
  const onlyErrorParticipant =
    errorParticipants.length === 1 ? errorParticipants[0] : undefined;
  const hasParticipantSwitchModelNotice =
    onlyErrorParticipant !== undefined &&
    onlyErrorParticipant.actorRole === "worker" &&
    (onlyErrorParticipant.issue === "model_unavailable" ||
      onlyErrorParticipant.issue === "quota_exhausted" ||
      onlyErrorParticipant.issue === "provider_quota_exhausted");

  const taskTurnFailure = useMemo(
    () =>
      isTask && (state.taskTurnFailed?.messageId || openRunSwitch)
        ? {
            failedMessageId: state.taskTurnFailed?.messageId,
            openSwitch: hasParticipantSwitchModelNotice ? undefined : openRunSwitch,
            ...(stationUpdateDeviceId
              ? {
                  updateRuntime: (runtime: "claude" | "codex" | "cursor" | "copilot") =>
                    callCore("stations.updateRuntime", {
                      workspace: threadWorkspaceId,
                      device: stationUpdateDeviceId,
                      runtime,
                      lang: locale,
                    }),
                  readRuntimeUpdate: (
                    station: string,
                    runtime: "claude" | "codex" | "cursor" | "copilot"
                  ) =>
                    callCore("stations.runtimeUpdateStatus", {
                      workspace: threadWorkspaceId,
                      station,
                      runtime,
                      lang: locale,
                    }),
                }
              : {}),
          }
        : undefined,
    [
      callCore,
      hasParticipantSwitchModelNotice,
      isTask,
      locale,
      openRunSwitch,
      state.taskTurnFailed?.messageId,
      stationUpdateDeviceId,
      threadWorkspaceId,
    ]
  );
  // A Loop Task stays in progress between runs; its Activity reads as working only while an Agent is.
  const taskAgentWorking = (
    state.participantStatuses ??
    (state.participantStatus ? [state.participantStatus] : [])
  ).some((status) => status.state === "active");
  // A coding Task's changes open as a tab of the sidebar, at the file pressed in the panel.
  const sandboxBranch =
    state.taskRun?.place.kind === "sandbox"
      ? state.taskRun.place.repo?.branch
      : undefined;
  const isSandboxTask = state.taskRun?.place.kind === "sandbox";
  // A coding Task: a sandbox Task with a repository. One without has no changes or pull request.
  const isCodingTask =
    state.taskRun?.place.kind === "sandbox" && state.taskRun.place.repo !== undefined;
  const sandboxBase =
    state.taskRun?.place.kind === "sandbox"
      ? state.taskRun.place.repo?.baseRef
      : undefined;
  const sandboxOwner =
    state.taskRun?.place.kind === "sandbox"
      ? state.taskRun.place.repo?.owner
      : undefined;
  const sandboxRepoName =
    state.taskRun?.place.kind === "sandbox"
      ? state.taskRun.place.repo?.name
      : undefined;
  const sandboxReady =
    state.taskRun?.place.kind === "sandbox" && state.taskRun.place.state === "ready";
  const openCodingChanges = useMemo(
    () =>
      sidebar && isCodingTask && workspaceId && threadGroupId && taskConversationId
        ? (file?: string) =>
            sidebar.openCodingChanges(
              sidebar.getActiveHost() ?? {
                workspaceId,
                groupId: threadGroupId,
                conversationId: taskConversationId,
              },
              {
                workspaceId,
                taskId: taskConversationId,
                ready: sandboxReady,
                ...(file ? { file } : {}),
                ...(sandboxBranch ? { branch: sandboxBranch } : {}),
                ...(sandboxBase ? { base: sandboxBase } : {}),
                ...(sandboxOwner && sandboxRepoName
                  ? { repo: { owner: sandboxOwner, name: sandboxRepoName } }
                  : {}),
              }
            )
        : undefined,
    [
      isCodingTask,
      sandboxReady,
      sandboxBase,
      sandboxOwner,
      sandboxRepoName,
      sandboxBranch,
      sidebar,
      taskConversationId,
      threadGroupId,
      workspaceId,
    ]
  );
  // A file the Task's Agents attached opens in the sidebar's file preview, as its attachment in the chat does.
  const openTaskFile = useMemo(
    () =>
      sidebar &&
      hasCanonicalConversation &&
      workspaceId &&
      threadGroupId &&
      taskConversationId
        ? (file: TaskFile) =>
            sidebar.openFilePreview(
              sidebar.getActiveHost() ?? {
                workspaceId,
                groupId: threadGroupId,
                conversationId: taskConversationId,
              },
              {
                groupId: threadGroupId,
                conversationId: file.conversation_id,
                messageId: file.message_id,
                attachmentIndex: file.index,
                // A Task together's file is read from its own folder.
                ...(file.path ? { workspacePath: file.path } : {}),
                fileName: file.file_name,
                ...(file.mime_type ? { mimeType: file.mime_type } : {}),
                size: file.size,
              }
            )
        : undefined,
    [hasCanonicalConversation, sidebar, taskConversationId, threadGroupId, workspaceId]
  );
  // A Worker session's history opens as the participants' over the thread do, on the devices that show histories.
  const openWorkerSession = useMemo(
    () =>
      sidebar && sessionHistories && workspaceId && threadGroupId && taskConversationId
        ? (session: ChatWorkerSession) =>
            sidebar.openSessionHistory(
              sidebar.getActiveHost() ?? {
                workspaceId,
                groupId: threadGroupId,
                conversationId: taskConversationId,
              },
              {
                groupId: threadGroupId,
                participant: {
                  conversationId: taskConversationId,
                  participantId: session.participantId,
                  actorRole: "worker",
                  name: session.label,
                },
              }
            )
        : undefined,
    [sessionHistories, sidebar, taskConversationId, threadGroupId, workspaceId]
  );
  // A document an Agent sends while the reader is in its chat opens beside the chat: its tab comes to the front
  // when the document is new there, and a tab that already shows an earlier version of it takes this one, as it
  // takes a version the reader sends. Only a
  // message that arrives after the conversation was first read counts, so opening a chat never opens its old files.
  const documentsSince = useRef<{ conversationId: string; seq: number } | undefined>(
    undefined
  );
  const openDocument = sidebar?.openFilePreview;
  const getSidebarHost = sidebar?.getActiveHost;
  useEffect(() => {
    if (state.status !== "ready" || !taskConversationId) return;
    const latest = state.serverMessages.at(-1)?.seq ?? 0;
    const since = documentsSince.current;
    documentsSince.current = { conversationId: taskConversationId, seq: latest };
    if (
      since?.conversationId !== taskConversationId ||
      latest <= since.seq ||
      variant === "rail" ||
      !surfaceActive ||
      !openDocument ||
      !workspaceId ||
      !threadGroupId
    )
      return;
    const place = { groupId: threadGroupId, conversationId: taskConversationId };
    const host = getSidebarHost?.() ?? { workspaceId, ...place };
    for (let i = 0; i < state.serverMessages.length; i += 1) {
      const message = state.serverMessages[i]!;
      if (
        (message.seq ?? 0) <= since.seq ||
        (message.role !== "assistant" && message.role !== "user")
      )
        continue;
      // Never auto-pop the right document sidebar on Home Widget request turns.
      if (
        message.role === "assistant" &&
        isHomeWidgetAssistantTurn(state.serverMessages, i)
      ) {
        continue;
      }
      for (const attachment of message.attachments) {
        if (
          attachment.attachmentIndex === undefined ||
          !attachment.fileName ||
          filePreviewKind(attachment.fileName, attachment.mimeType) !== "markdown"
        )
          continue;
        openDocument(
          host,
          {
            ...place,
            messageId: message.messageId,
            attachmentIndex: attachment.attachmentIndex,
            fileName: attachment.fileName,
            ...(attachment.mimeType ? { mimeType: attachment.mimeType } : {}),
            ...(attachment.size === undefined ? {} : { size: attachment.size }),
          },
          // The page names the writer as Comma, whichever of its Agents wrote the file. The reader's own version
          // (an edit of the page, sent) is written by no one: it only takes the tab the document has.
          message.role === "assistant"
            ? { writer: messages.file_preview_document_writer() }
            : {}
        );
      }
      // A version the reader sent (an edit of the page, a restored version) is a file of the Group's uploads.
      for (const file of sentDocuments(message))
        openDocument(host, { ...place, messageId: message.messageId, ...file }, {});
    }
  }, [
    getSidebarHost,
    messages,
    openDocument,
    state.serverMessages,
    state.status,
    surfaceActive,
    taskConversationId,
    threadGroupId,
    variant,
    workspaceId,
  ]);
  // A Task file added from its row's menu joins this chat's message by reference, as an attachment's does.
  const attachConversationFiles = actions.attachConversationFiles;
  const attachTaskFile = useMemo(
    () =>
      attachConversationFiles
        ? (file: TaskFile) =>
            attachConversationFiles([
              {
                conversationId: file.conversation_id,
                messageId: file.message_id,
                index: file.index,
                name: file.file_name,
                size: file.size,
              },
            ])
        : undefined,
    [attachConversationFiles]
  );
  // The sandbox's terminal opens as a browser tab of the sidebar where the app embeds one; the browser outside else.
  const embedsBrowser = getNativeBridge().platform === "electron";
  const openCodingTerminal = useMemo(
    () =>
      sidebar &&
      embedsBrowser &&
      isSandboxTask &&
      workspaceId &&
      threadGroupId &&
      taskConversationId
        ? (url: string) =>
            sidebar.openBrowser(
              sidebar.getActiveHost() ?? {
                workspaceId,
                groupId: threadGroupId,
                conversationId: taskConversationId,
              },
              // One terminal tab per Task: opened again, it comes to the front and reconnects.
              {
                kind: "terminal",
                taskId: taskConversationId,
                title: messages.coding_terminal_tab(),
                url,
              }
            )
        : undefined,
    [
      embedsBrowser,
      isSandboxTask,
      messages,
      sidebar,
      taskConversationId,
      threadGroupId,
      workspaceId,
    ]
  );
  // One target for the panel's reads and the prompt: a new object each render would read the sandbox again each render.
  const codingTarget = useMemo(
    () =>
      isSandboxTask && workspaceId && taskConversationId
        ? { workspaceId, taskId: taskConversationId }
        : undefined,
    [isSandboxTask, taskConversationId, workspaceId]
  );
  // What the conversation knows of a coding Task now, for the surfaces outside its panel (the sidebar's Changes tab).
  const sandboxPlaceState =
    state.taskRun?.place.kind === "sandbox" ? state.taskRun.place.state : undefined;
  useEffect(() => {
    if (taskConversationId && sandboxPlaceState !== undefined)
      publishCodingTaskFacts(taskConversationId, {
        placeState: sandboxPlaceState,
        working: taskAgentWorking,
      });
  }, [sandboxPlaceState, taskAgentWorking, taskConversationId]);
  const browserParticipantId = isTask
    ? state.boundWorker?.participantId
    : state.participantStatus?.conversationId === conversationId
      ? state.participantStatus?.participantId
      : undefined;
  // The browser a Task's Worker runs is its host's: a member is not shown it, so does not ask for it.
  const { browser: rawBrowser, refresh: refreshBrowser } = useSessionBrowser(
    surfaceActive && live && !membership,
    workspaceId,
    conversationId,
    browserParticipantId
  );
  // The browser floats over the chat or is docked as a Chat Sidebar tab; the place is the browser's, so the trigger,
  // the floating panel and the tab follow one another.
  const rawBrowserKey =
    rawBrowser && workspaceId ? agentBrowserId(workspaceId, rawBrowser) : undefined;
  const browserClosedLocally = useAgentBrowserClosed(
    rawBrowserKey,
    rawBrowser?.updated_at
  );
  const browser = browserClosedLocally ? undefined : rawBrowser;
  const browserKey = browser ? rawBrowserKey : undefined;
  const browserPlace = useAgentBrowserPlace(browserKey);
  const [inlineBrowserOpen, setInlineBrowserOpen] = useState<
    { key: string; source: "auto" | "user" } | undefined
  >(undefined);
  const inlineBrowserOpenKey = inlineBrowserOpen?.key;
  const [collapsedRequestId, setCollapsedRequestId] = useState<string | undefined>(
    undefined
  );
  const inlineTailBrowserRef = useRef<HTMLDivElement | null>(null);
  const matchingBrowserRequestIdRef = useRef<string | undefined>(undefined);
  // A browser that closed, or another one in its place, starts hidden the next time; leaving the chat hides a
  // floating one, while a docked tab stays in the sidebar.
  const shownBrowserKey = useRef<string | undefined>(undefined);
  useEffect(() => {
    const previous = shownBrowserKey.current;
    shownBrowserKey.current = browserKey;
    if (previous && previous !== browserKey) {
      setAgentBrowserPlace(previous, "closed");
      setInlineBrowserOpen(undefined);
      setCollapsedRequestId(undefined);
    }
  }, [browserKey]);
  useEffect(
    () => () => {
      const key = shownBrowserKey.current;
      if (key && agentBrowserPlace(key) === "floating")
        setAgentBrowserPlace(key, "closed");
    },
    []
  );
  const dockedBrowser = useRef<{ host: ChatSidebarHost; id: string } | undefined>(
    undefined
  );
  useEffect(() => {
    const docked = dockedBrowser.current;
    const host =
      sidebar && workspaceId && taskConversationId
        ? (sidebar.getActiveHost() ?? {
            workspaceId,
            groupId: threadGroupId,
            conversationId: taskConversationId,
          })
        : undefined;
    if (
      browserPlace === "docked" &&
      browser &&
      browserKey &&
      workspaceId &&
      conversationId &&
      host
    ) {
      // Docked once: a later read of the same browser leaves the tab, and the tab the reader shows, as they are.
      if (docked?.id === browserKey) return;
      if (docked) sidebar?.closeAgentBrowser(docked.host, docked.id);
      dockedBrowser.current = { host, id: browserKey };
      sidebar?.openAgentBrowser(host, {
        id: browserKey,
        workspaceId,
        binding: browser,
        conversationId,
        participantId: browserParticipantId,
      });
      return;
    }
    if (docked) {
      dockedBrowser.current = undefined;
      sidebar?.closeAgentBrowser(docked.host, docked.id);
    }
  }, [
    browser,
    browserKey,
    browserParticipantId,
    browserPlace,
    conversationId,
    sidebar,
    taskConversationId,
    threadGroupId,
    workspaceId,
  ]);
  const openAgentBrowser = useCallback(
    (target?: { agentId: string; sessionId: string }) => {
      if (target) {
        if (!workspaceId) {
          refreshBrowser();
          return;
        }
        const matchesDiscovered =
          browser &&
          browser.agent_id === target.agentId &&
          browser.session_id === target.sessionId;
        if (!matchesDiscovered) {
          // Do not open a stale/unrelated browser in place of the requested target.
          refreshBrowser();
          return;
        }
        const targetKey = agentBrowserId(workspaceId, {
          agent_id: target.agentId,
          session_id: target.sessionId,
        });
        const currentPlace = agentBrowserPlace(targetKey);
        if (
          currentPlace === "docked" &&
          dockedBrowser.current?.id === targetKey &&
          sidebar
        ) {
          sidebar.selectAgentBrowser(dockedBrowser.current.host, targetKey);
        } else {
          setInlineBrowserOpen({ key: targetKey, source: "user" });
          setCollapsedRequestId(undefined);
        }
        return;
      }
      if (!browserKey || !browser) {
        refreshBrowser();
        return;
      }
      const matchingRequestId = matchingBrowserRequestIdRef.current;
      const currentPlace = agentBrowserPlace(browserKey);
      const isCurrentlyOpen =
        currentPlace !== "closed" ||
        (matchingRequestId !== undefined
          ? collapsedRequestId !== matchingRequestId
          : inlineBrowserOpenKey === browserKey);
      if (isCurrentlyOpen) {
        if (currentPlace !== "closed") setAgentBrowserPlace(browserKey, "closed");
        if (matchingRequestId !== undefined) {
          setCollapsedRequestId(matchingRequestId);
          setInlineBrowserOpen((prev) => (prev?.key === browserKey ? undefined : prev));
        } else {
          setInlineBrowserOpen(undefined);
        }
      } else if (matchingRequestId !== undefined) {
        setCollapsedRequestId(undefined);
      } else {
        setInlineBrowserOpen({ key: browserKey, source: "user" });
      }
    },
    [
      browser,
      browserKey,
      collapsedRequestId,
      inlineBrowserOpenKey,
      refreshBrowser,
      sidebar,
      workspaceId,
    ]
  );

  // Task Properties Whiteboard section state & atomic batch-apply handler
  const taskWhiteboardBoardId = whiteboardConversationId
    ? defaultConversationBoardId(whiteboardConversationId)
    : undefined;
  const loadedWhiteboardIndex = useSyncExternalStore(
    useCallback(
      (onStoreChange) =>
        taskGroupId && taskWhiteboardBoardId
          ? subscribeLoadedWhiteboardIndex(
              taskGroupId,
              taskWhiteboardBoardId,
              onStoreChange
            )
          : () => undefined,
      [taskGroupId, taskWhiteboardBoardId]
    ),
    () =>
      taskGroupId && taskWhiteboardBoardId
        ? getLoadedWhiteboardIndex(taskGroupId, taskWhiteboardBoardId)
        : null,
    () => null
  );
  const taskWhiteboardApplying = useSyncExternalStore(
    useCallback(
      (onStoreChange) =>
        taskGroupId && taskWhiteboardBoardId
          ? subscribeWhiteboardBatchApplying(
              taskGroupId,
              taskWhiteboardBoardId,
              onStoreChange
            )
          : () => undefined,
      [taskGroupId, taskWhiteboardBoardId]
    ),
    () =>
      taskGroupId && taskWhiteboardBoardId
        ? isWhiteboardBatchApplying(taskGroupId, taskWhiteboardBoardId)
        : false,
    () => false
  );
  const taskWhiteboardOpen = useSyncExternalStore(
    useCallback(
      (onStoreChange) =>
        taskGroupId && taskWhiteboardBoardId
          ? subscribeWhiteboardPanelActive(
              taskGroupId,
              taskWhiteboardBoardId,
              onStoreChange
            )
          : () => undefined,
      [taskGroupId, taskWhiteboardBoardId]
    ),
    () =>
      taskGroupId && taskWhiteboardBoardId
        ? isWhiteboardPanelActive(taskGroupId, taskWhiteboardBoardId)
        : false,
    () => false
  );
  const taskWhiteboardMediaItems = useMemo(
    () =>
      whiteboardEnabled && whiteboardConversationId
        ? extractTaskWhiteboardMediaItems(state.messages)
        : [],
    [state.messages, whiteboardConversationId, whiteboardEnabled]
  );
  const unplacedTaskWhiteboardItems = useMemo(() => {
    if (!loadedWhiteboardIndex) return taskWhiteboardMediaItems;
    return taskWhiteboardMediaItems.filter((item) => {
      if (
        loadedWhiteboardIndex.sourceKeys.has(
          whiteboardMediaSourceKey(item.messageId, item.attachmentIndex)
        )
      ) {
        return false;
      }
      if (item.blobUuid && loadedWhiteboardIndex.blobUuids.has(item.blobUuid)) {
        return false;
      }
      return true;
    });
  }, [loadedWhiteboardIndex, taskWhiteboardMediaItems]);

  const taskWhiteboardReadOnly = Boolean(
    membership &&
    ["completed", "cancelled", "archived"].includes(
      shownTaskStatus ?? presentation?.status ?? ""
    )
  );

  const handleTaskPanelWhiteboardAction = useCallback(async () => {
    if (
      !whiteboardEnabled ||
      !whiteboardConversationId ||
      !taskGroupId ||
      !taskWhiteboardBoardId ||
      !optionalSidebarActions
    ) {
      return;
    }
    const resolvedWorkspaceId = workspaceId ?? (membership ? taskGroupId : undefined);
    if (!resolvedWorkspaceId) return;

    const boardTitle =
      stateRef.current.conversation?.title?.trim() ||
      messages.whiteboard_default_title();

    const openBoard = () => {
      optionalSidebarActions.openWhiteboard(
        {
          workspaceId: resolvedWorkspaceId,
          groupId: taskGroupId,
          conversationId: whiteboardConversationId,
        },
        {
          boardId: taskWhiteboardBoardId,
          title: boardTitle,
          groupId: taskGroupId,
          conversationId: whiteboardConversationId,
          workspaceId: resolvedWorkspaceId,
        }
      );
      if (onOpenPage) onOpenPage();
    };

    if (taskWhiteboardReadOnly || unplacedTaskWhiteboardItems.length === 0) {
      openBoard();
      return;
    }

    const release = tryAcquireWhiteboardBatchApply(taskGroupId, taskWhiteboardBoardId);
    if (!release) return;

    try {
      openBoard();

      const itemsToApply = [...unplacedTaskWhiteboardItems];
      const boardClient = createCoreWhiteboardClient(
        callCore,
        membership
          ? {
              scope: "collaborator",
              groupId: taskGroupId,
              taskId: whiteboardConversationId,
            }
          : undefined
      );

      const results: Array<IncomingWhiteboardImage | null> = Array.from(
        { length: itemsToApply.length },
        () => null
      );
      let cursor = 0;
      const concurrency = Math.min(4, itemsToApply.length);

      const runWorker = async () => {
        while (cursor < itemsToApply.length) {
          const idx = cursor;
          cursor += 1;
          const item = itemsToApply[idx]!;
          try {
            const pinned = await boardClient.pinMessageAttachment(
              taskGroupId,
              whiteboardConversationId,
              item.messageId,
              item.attachmentIndex
            );
            if (!pinned.path) continue;

            const isVideo = item.kind === "video";
            const blob = isVideo
              ? undefined
              : ((await boardClient.fetchGroupFileBlob(taskGroupId, pinned.path)) ??
                undefined);
            const mimeType = isVideo
              ? inferVideoMimeType(item.fileName || "video.mp4", item.mimeType)
              : blob
                ? await detectBlobImageMime(blob, item.mimeType)
                : item.mimeType;

            let naturalWidth = isVideo ? 1280 : 1024;
            let naturalHeight = isVideo ? 720 : 1024;
            const durationMs = isVideo ? 0 : undefined;

            if (!isVideo && blob) {
              const dims = await measureImageBlobDimensions(blob);
              naturalWidth = dims.width;
              naturalHeight = dims.height;
            }

            results[idx] = {
              id: `${pinned.path}-${uiClock.now()}-${idx}`,
              kind: isVideo ? "video" : "image",
              groupId: taskGroupId,
              conversationId: whiteboardConversationId,
              boardId: taskWhiteboardBoardId,
              title: whiteboardMediaFileStem(item.fileName),
              asset: {
                file_path: pinned.path,
                mime_type: mimeType,
                source_conversation_id: whiteboardConversationId,
                source_message_id: item.messageId,
                source_attachment_index: item.attachmentIndex,
                ...(item.blobUuid ? { source_blob_uuid: item.blobUuid } : {}),
              },
              naturalWidth,
              naturalHeight,
              ...(durationMs !== undefined ? { durationMs } : {}),
              ...(blob ? { blob } : {}),
            };
          } catch {
            /* Graceful per-item skip so one failure never blocks the batch. */
          }
        }
      };

      await Promise.all(Array.from({ length: concurrency }, () => runWorker()));
      const readyItems = results.filter(
        (entry): entry is IncomingWhiteboardImage => entry !== null
      );
      if (readyItems.length === 0) {
        toast.error(messages.whiteboard_error_pin());
        return;
      }

      enqueueIncomingWhiteboardBatch({
        groupId: taskGroupId,
        conversationId: whiteboardConversationId,
        boardId: taskWhiteboardBoardId,
        items: readyItems,
      });
    } finally {
      release();
    }
  }, [
    callCore,
    membership,
    messages,
    onOpenPage,
    optionalSidebarActions,
    taskGroupId,
    taskWhiteboardBoardId,
    taskWhiteboardReadOnly,
    unplacedTaskWhiteboardItems,
    whiteboardConversationId,
    whiteboardEnabled,
    workspaceId,
  ]);

  // The moment to propose the branch: the coding Task in review or done, its sandbox running or not (Comma opens the
  // pushed branch on GitHub once it is gone). Through a Worker's turn the prompt stays and waits.
  const pullRequestDue =
    isCodingTask &&
    (headerTaskStatus === "needs_review" || headerTaskStatus === "done");
  const taskPanelProps =
    showTaskPanel && presentation
      ? {
          activity: taskActivity,
          activityWorking: taskAgentWorking,
          browser:
            browser && browserKey
              ? {
                  control: browser.control,
                  open:
                    browserPlace !== "closed" || inlineBrowserOpenKey === browserKey,
                }
              : undefined,
          conversation: {
            ...presentation,
            status: shownTaskStatus ?? presentation.status,
            // Where its host asked for it (a channel, a device) is the host's: a member is not told.
            ...(membership ? { origin: undefined, client_platform: undefined } : {}),
          },
          groupId: threadGroupId,
          loop: taskLoop,
          run: state.taskRun,
          workerSessions: state.workerSessions,
          onOpenWorkerSession: openWorkerSession,
          // A coding Task's panel reads its changes and record from its sandbox, and acts on it.
          coding: codingTarget,
          onSwitchRun: openRunSwitch,
          onOpenTasksFilter,
          onReadEarlierActivity: readEarlierActivity,
          onRevealActivityStep: revealActivityStep,
          onOpenBrowser: browser && browserKey ? () => openAgentBrowser() : undefined,
          whiteboard:
            whiteboardEnabled &&
            whiteboardConversationId &&
            taskGroupId &&
            optionalSidebarActions &&
            (workspaceId || membership)
              ? {
                  unplacedCount: unplacedTaskWhiteboardItems.length,
                  hasNodes: (loadedWhiteboardIndex?.nodeCount ?? 0) > 0,
                  open: taskWhiteboardOpen,
                  applying: taskWhiteboardApplying,
                  readOnly: taskWhiteboardReadOnly,
                }
              : undefined,
          onWhiteboardAction:
            whiteboardEnabled &&
            whiteboardConversationId &&
            taskGroupId &&
            optionalSidebarActions &&
            (workspaceId || membership)
              ? () => void handleTaskPanelWhiteboardAction()
              : undefined,
          onOpenCodingChanges: openCodingChanges,
          onOpenCodingTerminal: openCodingTerminal,
          // A Task together the account joined: its host's files, labels and status are not the member's; a done one
          // says so in the composer. It carries no labels: it runs in a Group of its own,
          // apart from the host's labels.
          ...(membership
            ? { labeled: false, properties: false, onOpenFile: openTaskFile }
            : togetherRole === "host"
              ? {
                  labeled: false,
                  onOpenFile: openTaskFile,
                  onAttachFile: attachTaskFile,
                }
              : {
                  onOpenFile: openTaskFile,
                  onAttachFile: attachTaskFile,
                  onSetLabels: hasCanonicalConversation
                    ? actions.setTaskLabels
                    : undefined,
                }),
          members:
            taskConversationId &&
            (peopleEnabled || togetherTask || Boolean(membership)) ? (
              <TaskMembers
                changes={memberChanges}
                conversationId={taskConversationId}
                groupId={taskGroupId}
                onCloseCollaboration={
                  canSetTaskStatus && !membership
                    ? async () => {
                        const ok = await handleSetTaskStatus("cancelled");
                        if (ok === true) {
                          toast.success(messages.people_collab_closed_toast());
                        } else if (ok === false) {
                          toast.error(messages.task_requests_failed());
                        }
                      }
                    : undefined
                }
                together={togetherTask}
                done={["completed", "ready_for_review"].includes(
                  shownTaskStatus ?? presentation.status ?? ""
                )}
                workspaceId={threadWorkspaceId}
              />
            ) : undefined,
          onSetStatus: canSetTaskStatus ? handleSetTaskStatus : undefined,
          statusState: taskStatusState,
        }
      : undefined;

  // Task work behind the Router's status, or this chat's Workers while the
  // Router is idle. A Task view lists its own Participants instead, and a
  // retained surface that is not shown follows no Task.
  const followsTasks = surfaceActive && !isTask && Boolean(threadGroupId) && live;
  // A view that follows no Task reads no Task rows, so their changes do not render it.
  const createdTasks = useChatCreatedTasks({
    groupId: threadGroupId,
    messages: followsTasks ? state.messages : NO_MESSAGES,
  });
  const activityFocus = useActivityFocus({
    createdTasks,
    enabled: followsTasks,
    groupId: threadGroupId,
    messages: state.messages,
    participantStatus: state.participantStatus,
  });
  // A Task card under each message that announced a Task. Its Workers' steps
  // follow the reply slot's rule.
  const taskCards = useChatTaskCards(state.messages, surfaceActive && live);
  // The bubble opens a Task the way this surface's Task chips do.
  const focusTaskLink = useCallback(
    (task: ActivityFocusTask) => {
      const taskTitle = task.title || messages.chat_ref_task();
      return renderInlineTaskLink(resolvedInlineTaskLinkAdapter, {
        ariaLabel: messages.tasks_open({ title: taskTitle }),
        conversationId: task.conversationId,
        groupId: task.groupId,
        title: taskTitle,
        workspaceId: threadWorkspaceId,
      });
    },
    [messages, resolvedInlineTaskLinkAdapter, threadWorkspaceId]
  );

  const workerVendor = state.taskRun?.vendor;
  // Whom the Task's running sandbox shows its screen, while something is on it; none otherwise.
  const sandboxScreen = useMemo(
    () =>
      runPlace?.kind === "sandbox" &&
      runPlace.state === "ready" &&
      runPlace.screenActive &&
      runPlace.screenOwner &&
      runPlace.screenDevice
        ? { owner: runPlace.screenOwner, device: runPlace.screenDevice }
        : undefined,
    [runPlace]
  );
  const screenLive = useCodingScreenLive(sandboxScreen !== undefined, state.messages);
  const delegatedMedia = useDelegatedMediaGeneration({
    conversationKey: selectedConversationId ?? state.conversation?.id ?? "",
    createdTasks,
    enabled: followsTasks,
    messages: state.messages,
    participantStatus: state.participantStatus,
    activityFocus,
  });
  const { awaited: awaitedMedia, landings: mediaLandings } = useMediaGeneration({
    conversationKey: selectedConversationId ?? state.conversation?.id ?? "",
    enabled: followsTasks,
    messages: state.messages,
    activity: state.activity,
    participantStatus: state.participantStatus,
    participantStatuses: state.participantStatuses,
    streaming: state.reply?.streaming === true,
    delegated: delegatedMedia,
  });
  const responseFeedback = useCallback(
    ({ hasResponse }: { hasResponse: boolean }) => (
      <>
        <ParticipantStatusSlot
          hasResponse={hasResponse}
          activity={state.activity}
          reserveSpace={false}
          streaming={state.reply?.streaming === true}
          optimisticThinking={state.reply?.thinking === true}
          participantStatus={state.participantStatus}
          participantStatuses={state.participantStatuses}
          replyTimedOut={state.reply?.timedOut === true}
          focus={activityFocus}
          taskLink={focusTaskLink}
          workerVendor={workerVendor}
          onSwitchRun={openRunSwitch}
          workerStarting={taskStarting}
          liveMilestone={isTask ? state.taskActivity?.liveMilestone : undefined}
          workspaceId={workspaceId}
        />
        {awaitedMedia.map((kind) => (
          <ChatMediaGeneratingCard
            key={kind}
            kind={kind}
            nodeId={
              selectedConversationId ??
              state.conversation?.id ??
              "chat-image-generating"
            }
            surfaceActive={surfaceActive}
          />
        ))}
        <FocusComputerUseScreens
          activeParticipant={
            threadGroupId &&
            state.participantStatus?.state === "active" &&
            Boolean(state.participantStatus.participantId)
              ? {
                  conversationId: state.participantStatus.conversationId,
                  groupId: threadGroupId,
                  participantId: state.participantStatus.participantId,
                }
              : undefined
          }
          focus={activityFocus}
        />
      </>
    ),
    [
      state.activity,
      state.reply,
      state.participantStatus,
      state.participantStatuses,
      activityFocus,
      focusTaskLink,
      threadGroupId,
      workerVendor,
      taskStarting,
      openRunSwitch,
      isTask,
      state.taskActivity?.liveMilestone,
      awaitedMedia,
      selectedConversationId,
      state.conversation?.id,
      surfaceActive,
      workspaceId,
    ]
  );
  // The newest reply's identity: a Router reply may have filed label
  // proposals, which the chat then offers for confirmation in place.
  const latestReplyKey = useMemo(() => {
    for (let index = state.messages.length - 1; index >= 0; index -= 1) {
      const message = state.messages[index];
      if (message?.role === "assistant") return message.messageId;
    }
    return undefined;
  }, [state.messages]);
  // The Group's shared label catalog. The card reads it too, and every
  // proposal mutation hands the fresh catalog back through `replace`.
  const { catalog: labelCatalog } = useTaskLabelsCatalog(threadGroupId, !isTask);
  // Which proposals the cards have already shown: a card remounts whenever its
  // reply moves, and only a proposal it never showed asks for the room.
  const [shownLabelProposalIds] = useState(() => new Set<string>());
  // A proposal records when it was filed, not the reply that filed it. Each card
  // belongs to the reply nearest that time: it holds that reply's place in the
  // transcript, so a later round neither drags an older card along nor hides the
  // new decision at the bottom. Only a card that still asks for a decision keeps
  // its reply's turn mounted; a settled one shows when the reader reaches it.
  const labelProposalsTails = useMemo(() => {
    if (isTask || !live || !threadGroupId || !conversationId) return undefined;
    const groups = groupLabelProposalsByAnchor(
      conversationLabelProposals(labelCatalog, conversationId),
      state.messages
    );
    // The newest round is the latest reply's. A decision filed before the
    // loaded history waits on the tail, but it is older than any loaded round.
    const newest =
      groups.findLast((group) => group.messageId !== undefined) ?? groups.at(-1);
    return [
      ...groups.map((group) => ({
        awaitsDecision: group.proposals.some(
          (proposal) => proposal.status === "pending"
        ),
        key: group.messageId ?? "tail",
        messageId: group.messageId,
        node: (
          <ChatLabelProposals
            conversationId={conversationId}
            groupId={threadGroupId}
            proposals={group.proposals}
            replyKey={undefined}
            revealOnAppear={group === newest}
            shownProposalIds={shownLabelProposalIds}
            workspaceId={threadWorkspaceId}
          />
        ),
      })),
      {
        // The card is what notices proposals a new reply files. This one shows
        // none of its own and waits on the newest turn, which stays mounted; a
        // reply's own card can sit above the window, unmounted.
        key: "proposals",
        messageId: undefined,
        node: (
          <ChatLabelProposals
            conversationId={conversationId}
            groupId={threadGroupId}
            proposals={noLabelProposals}
            replyKey={latestReplyKey}
            shownProposalIds={shownLabelProposalIds}
            workspaceId={threadWorkspaceId}
          />
        ),
      },
    ];
  }, [
    conversationId,
    isTask,
    labelCatalog,
    latestReplyKey,
    live,
    shownLabelProposalIds,
    state.messages,
    threadGroupId,
    threadWorkspaceId,
  ]);
  const {
    allRequests: allLiveAgentRequests,
    cards: requestCards,
    tails: requestTails,
  } = useAgentRequests({
    live: surfaceActive && live === true,
    groupId: threadGroupId,
    conversationId,
    workspaceId: threadWorkspaceId || undefined,
    messages: state.messages,
    threadsFolded: threadHost?.folded === true,
  });
  const pendingBrowserRequest = useMemo(() => {
    let latest:
      | Extract<(typeof allLiveAgentRequests)[number], { type: "browser_control" }>
      | undefined;
    for (const request of allLiveAgentRequests) {
      if (request.type === "browser_control" && request.status === "pending") {
        latest = request;
      }
    }
    return latest;
  }, [allLiveAgentRequests]);
  // Track which browser_control request ids arrived live after the conversation
  // first settled its initial snapshot, so only ontological arrivals animate.
  const seenBrowserRequestScope = useRef<string | undefined>(undefined);
  const seenBrowserRequestIds = useRef<Set<string>>(new Set());
  const [liveBrowserRequestIds, setLiveBrowserRequestIds] = useState<
    ReadonlySet<string>
  >(() => new Set());
  useEffect(() => {
    const scope = conversationId ?? "";
    const pendingIds = allLiveAgentRequests
      .filter((r) => r.type === "browser_control" && r.status === "pending")
      .map((r) => r.id);
    if (seenBrowserRequestScope.current !== scope) {
      seenBrowserRequestScope.current = scope;
      seenBrowserRequestIds.current = new Set(pendingIds);
      setLiveBrowserRequestIds(new Set());
      return;
    }
    const newlyArrived: string[] = [];
    for (const id of pendingIds) {
      if (!seenBrowserRequestIds.current.has(id)) {
        seenBrowserRequestIds.current.add(id);
        newlyArrived.push(id);
      }
    }
    if (newlyArrived.length > 0) {
      setLiveBrowserRequestIds((prev) => {
        const next = new Set(prev);
        for (const id of newlyArrived) next.add(id);
        return next;
      });
    }
  }, [allLiveAgentRequests, conversationId]);
  const hasMatchingBrowserRequest = Boolean(
    pendingBrowserRequest &&
    browser &&
    pendingBrowserRequest.browser.agentId === browser.agent_id &&
    pendingBrowserRequest.browser.sessionId === browser.session_id
  );
  const matchingBrowserRequestId = hasMatchingBrowserRequest
    ? pendingBrowserRequest?.id
    : undefined;
  matchingBrowserRequestIdRef.current = matchingBrowserRequestId;
  const conflictingPendingRequest = Boolean(
    pendingBrowserRequest && !hasMatchingBrowserRequest
  );
  const autoFallbackSuppressed = Boolean(
    conflictingPendingRequest && inlineBrowserOpen?.source === "auto"
  );
  useEffect(() => {
    if (conflictingPendingRequest) {
      setInlineBrowserOpen((prev) => (prev?.source === "auto" ? undefined : prev));
    }
  }, [conflictingPendingRequest]);
  const browserOpen =
    browserPlace !== "closed" ||
    (browserKey !== undefined &&
      (matchingBrowserRequestId !== undefined
        ? collapsedRequestId !== matchingBrowserRequestId
        : inlineBrowserOpenKey === browserKey && !autoFallbackSuppressed));
  const browserRequestContext = useMemo<AgentBrowserRequestContextValue>(
    () => ({
      onOpenBrowser: workspaceId ? openAgentBrowser : undefined,
      browserOpen,
      inlineBrowser:
        browser && browserKey && live && workspaceId
          ? {
              workspaceId,
              binding: browser,
              place: browserPlace,
              canDock: Boolean(sidebar && taskConversationId),
              activeRequestId: pendingBrowserRequest?.id,
              animateEntranceIds: liveBrowserRequestIds,
              collapsed:
                matchingBrowserRequestId !== undefined &&
                collapsedRequestId === matchingBrowserRequestId,
              onExpandInline: () => setCollapsedRequestId(undefined),
              onRefresh: refreshBrowser,
              onPlace: (place: "closed" | "floating" | "docked") =>
                setAgentBrowserPlace(browserKey, place),
            }
          : undefined,
    }),
    [
      browser,
      browserKey,
      browserOpen,
      browserPlace,
      collapsedRequestId,
      live,
      liveBrowserRequestIds,
      matchingBrowserRequestId,
      openAgentBrowser,
      pendingBrowserRequest?.id,
      refreshBrowser,
      sidebar,
      taskConversationId,
      workspaceId,
    ]
  );
  // A pending browser_control request arrives over SSE immediately: refresh the
  // 10s-polled sessionBrowser binding once when missing or mismatched so the live browser mounts inline.
  const refreshedForBrowserRequest = useRef<string | undefined>(undefined);
  useEffect(() => {
    if (!pendingBrowserRequest) {
      refreshedForBrowserRequest.current = undefined;
      return;
    }
    if (
      refreshedForBrowserRequest.current !== pendingBrowserRequest.id &&
      (!browser || !hasMatchingBrowserRequest || browser.control !== "handoff_pending")
    ) {
      refreshedForBrowserRequest.current = pendingBrowserRequest.id;
      refreshBrowser();
    }
  }, [browser, hasMatchingBrowserRequest, pendingBrowserRequest, refreshBrowser]);
  // Open inline in chat when a legacy session enters `handoff_pending` without
  // any pending `browser_control` card; never auto-float or hijack a mismatched pending card.
  const browserHandoffKey =
    !pendingBrowserRequest && browser?.control === "handoff_pending" && browserKey
      ? `binding:${browserKey}`
      : undefined;
  useEffect(() => {
    if (
      !browserHandoffKey ||
      !surfaceActive ||
      !live ||
      !browserKey ||
      (variant !== "home" && hasAgentBrowserAutoOpened(browserHandoffKey))
    ) {
      return;
    }
    markAgentBrowserAutoOpened(browserHandoffKey);
    if (agentBrowserPlace(browserKey) === "closed") {
      setInlineBrowserOpen((prev) =>
        prev?.key === browserKey ? prev : { key: browserKey, source: "auto" }
      );
    }
  }, [browserHandoffKey, browserKey, live, surfaceActive, variant]);
  const anchoredTails = useMemo(
    () =>
      requestTails.length === 0
        ? labelProposalsTails
        : [...(labelProposalsTails ?? []), ...requestTails],
    [labelProposalsTails, requestTails]
  );
  const inlineTailBrowser = useMemo(
    () =>
      !hasMatchingBrowserRequest &&
      !autoFallbackSuppressed &&
      browser &&
      browserKey &&
      live &&
      workspaceId &&
      browserPlace === "closed" &&
      inlineBrowserOpenKey === browserKey ? (
        <div
          className="comma-agent-browser-inline"
          data-testid="agent-browser-inline-tail"
          ref={inlineTailBrowserRef}
        >
          <AgentBrowserPanel
            key={browserKey}
            binding={browser}
            canDock={Boolean(sidebar && taskConversationId)}
            canHide={variant !== "home"}
            id={browserPanelId}
            onClosed={() => {
              markAgentBrowserClosed(browserKey, browser.updated_at);
              setInlineBrowserOpen(undefined);
              setAgentBrowserPlace(browserKey, "closed");
            }}
            onPlace={(place) => {
              if (place === "floating" && inlineTailBrowserRef.current) {
                recordAgentBrowserOrigin(
                  browserKey,
                  inlineTailBrowserRef.current.getBoundingClientRect()
                );
              }
              if (place === "closed") setInlineBrowserOpen(undefined);
              setAgentBrowserPlace(browserKey, place);
            }}
            onRefresh={refreshBrowser}
            place="inline"
            workspaceId={workspaceId}
          />
        </div>
      ) : null,
    [
      autoFallbackSuppressed,
      browser,
      browserKey,
      browserPanelId,
      browserPlace,
      hasMatchingBrowserRequest,
      inlineBrowserOpenKey,
      live,
      refreshBrowser,
      sidebar,
      taskConversationId,
      variant,
      workspaceId,
    ]
  );
  const transcriptTail = useMemo(
    () => (
      <>
        {inlineTailBrowser}
        {showTaskPanel ? null : taskReviewAction}
        {!isArchived && suggestionItems.length > 0 ? (
          <ChatSuggestionChips
            items={suggestionItems}
            onSelect={handleSelectSuggestion}
          />
        ) : null}
        {isTask ? responseFeedback({ hasResponse: false }) : null}
      </>
    ),
    [
      inlineTailBrowser,
      isTask,
      responseFeedback,
      showTaskPanel,
      taskReviewAction,
      isArchived,
      suggestionItems,
      handleSelectSuggestion,
    ]
  );

  useEffect(() => {
    if (
      settingTaskStatus !== undefined &&
      (settingTaskStatus.conversationId !== taskConversationId ||
        settingTaskStatus.version !== taskVersion)
    ) {
      setSettingTaskStatus(undefined);
    }
  }, [settingTaskStatus, taskConversationId, taskVersion]);

  useEffect(() => {
    if (
      acceptingTask !== undefined &&
      acceptingTask.conversationId === taskConversationId &&
      (acceptingTask.reviewVersion !== taskReviewVersion || !canAcceptTask)
    ) {
      setAcceptingTask(undefined);
    }
  }, [acceptingTask, canAcceptTask, taskConversationId, taskReviewVersion]);

  useEffect(() => {
    if (!mountedRef.current) {
      mountedRef.current = true;
      previousAssistantMessageId.current = latestAssistantMessageId;
      return;
    }

    if (
      latestAssistantMessageId &&
      latestAssistantMessageId !== previousAssistantMessageId.current
    ) {
      setReplyAnnouncementId((current) => current + 1);
    }
    previousAssistantMessageId.current = latestAssistantMessageId;
  }, [latestAssistantMessageId]);

  useEffect(() => {
    const nextExpiry = Math.min(...outgoingLaunches.map((launch) => launch.expiresAt));
    if (!Number.isFinite(nextExpiry)) return;

    const timer = uiClock.after(Math.max(0, nextExpiry - uiClock.now()), () => {
      const now = uiClock.now();
      setOutgoingLaunches((current) =>
        current.filter((launch) => launch.expiresAt > now)
      );
    });
    return () => timer();
  }, [outgoingLaunches]);

  // The thread sets the handle in its own effect, which runs before this one in the commit that shows it.
  useEffect(() => {
    if (!revealMessageId || !hasCanonicalConversation) return;
    const reveal = revealMessageHandleRef.current;
    if (!reveal) return;
    reveal(revealMessageId);
  }, [hasCanonicalConversation, revealMessageId]);

  const historyParticipants =
    state.participantStatuses ??
    (state.participantStatus ? [state.participantStatus] : []);
  const conversationContent =
    !hasCanonicalConversation && terminalError && variant !== "home" ? (
      <ChatBanner errorKind={state.errorKind} />
    ) : (
      <div
        className="comma-chat-drop-zone"
        data-drop-active={conversationDrop.dropActive ? "true" : undefined}
        ref={setChatPane}
        {...conversationDrop.shellDropProps}
      >
        {showLoadingState ? (
          <output
            aria-label={
              isTask
                ? messages.search_palette_loading_history()
                : messages.common_loading()
            }
            aria-busy="true"
            className="flex min-h-0 flex-1 items-center justify-center p-xl"
          >
            <span
              className={cx(
                "size-8 text-disabled transition-opacity duration-[var(--motion-duration-feedback-in)] motion-reduce:transition-none",
                delayedLoadingVisible ? "opacity-100" : "opacity-0"
              )}
              data-loading-visible={delayedLoadingVisible ? "true" : "false"}
            >
              {delayedLoadingVisible ? (
                <CommaLogoAnimation style={{ color: "inherit" }} aria-hidden="true" />
              ) : null}
            </span>
          </output>
        ) : (
          <>
            {/* The sandbox's live screen floats in the top-right corner of the chat pane (clear of the right-hand Task panel) while something is on it. */}
            {surfaceActive &&
            codingTarget &&
            threadGroupId &&
            sandboxScreen &&
            screenLive ? (
              <CodingScreenInline
                coding={codingTarget}
                containment={chatPane}
                device={sandboxScreen.device}
                groupId={threadGroupId}
                owner={sandboxScreen.owner}
              />
            ) : null}
            <ChatBanner
              errorKind={state.errorKind}
              inline={hasCanonicalConversation || state.messages.length > 0}
            />
            {sidebar &&
            workspaceId &&
            threadGroupId &&
            historyParticipants.length > 0 ? (
              <ConversationParticipants
                groupId={threadGroupId}
                participants={historyParticipants}
                taskRun={state.taskRun}
                onOpen={(participant) =>
                  sidebar.openSessionHistory(
                    sidebar.getActiveHost() ?? {
                      workspaceId,
                      groupId: threadGroupId,
                      conversationId: participant.conversationId,
                    },
                    { groupId: threadGroupId, participant }
                  )
                }
              />
            ) : null}
            {isArchived ? (
              <output className="block p-md text-sm text-secondary">
                {messages.tasks_archived_readonly()}{" "}
                <a href="/#/settings?category=archived-tasks">
                  {messages.tasks_archived_settings()}
                </a>
              </output>
            ) : null}
            <MarkdownStreamLinkDecoratorContext.Provider value={linkDecorator}>
              <InlineTaskLinkAdapterProvider adapter={resolvedInlineTaskLinkAdapter}>
                <ChatTaskCardsContext.Provider value={taskCards}>
                  <ProactiveReceiptContext.Provider value={recordProactiveInteraction}>
                    <DynamicUiLinkContext.Provider value={onOpenInCommaBrowser}>
                      <DynamicUiLinkMenuContext.Provider
                        value={handleDynamicUiLinkMenu}
                      >
                        <DynamicUiDraftContext.Provider value={replyFromDynamicUi}>
                          <QuestionCardActionsContext.Provider
                            value={questionCardActions}
                          >
                            <QuestionCardAttachmentsContext.Provider
                              value={questionAttachments}
                            >
                              <ThreadWorkerVendorContext.Provider value={workerVendor}>
                                <ThreadWorkerSessionsContext.Provider
                                  value={threadWorkerSessions}
                                >
                                  {/* In a Task together everyone calls its Worker by @Comma: its replies are signed so. */}
                                  <ThreadWorkerNameContext.Provider
                                    value={
                                      togetherRole
                                        ? messages.people_together_worker_name()
                                        : undefined
                                    }
                                  >
                                    <TaskRunSwitchContext.Provider
                                      value={taskRunSwitch}
                                    >
                                      <TaskTurnFailureContext.Provider
                                        value={taskTurnFailure}
                                      >
                                        <AgentRequestCardsContext.Provider
                                          value={requestCards}
                                        >
                                          <AgentBrowserRequestContext.Provider
                                            value={browserRequestContext}
                                          >
                                            <MiniAppTaskContext.Provider
                                              value={miniAppTask}
                                            >
                                              <MiniAppDraftContext.Provider
                                                value={draftFromMiniApp}
                                              >
                                                <RouterThreadBarContext.Provider
                                                  value={threadBar}
                                                >
                                                  <MediaLandingContext.Provider
                                                    value={mediaLandings}
                                                  >
                                                    <ConversationThread
                                                      live={live}
                                                      routerOnboarding={
                                                        routerOnboardingConfig
                                                      }
                                                      assistantDraft={
                                                        visibleAssistantDraft
                                                      }
                                                      assistantResponseSlotId={
                                                        state.conversation?.id ??
                                                        "conversation"
                                                      }
                                                      conversationId={
                                                        state.conversation?.id
                                                      }
                                                      conversationKind={
                                                        isTask
                                                          ? "agent_task"
                                                          : "user_chat"
                                                      }
                                                      defaultAssistantActorRole={
                                                        isTask ? undefined : "router"
                                                      }
                                                      groupId={threadGroupId}
                                                      afterMessages={transcriptTail}
                                                      anchoredTails={anchoredTails}
                                                      responseFeedback={
                                                        isTask
                                                          ? undefined
                                                          : responseFeedback
                                                      }
                                                      messages={state.messages}
                                                      originConversationId={
                                                        state.originConversationId
                                                      }
                                                      originMessages={
                                                        state.originMessages
                                                      }
                                                      hasEarlier={
                                                        state.history?.hasOlder === true
                                                      }
                                                      loadingEarlier={
                                                        state.history?.loadingOlder ===
                                                        true
                                                      }
                                                      onLoadEarlier={actions.older}
                                                      onOpenConversationRef={
                                                        onOpenConversationRef
                                                      }
                                                      onOutgoingAnimationComplete={
                                                        finishOutgoingLaunch
                                                      }
                                                      onPreviewLocalFile={
                                                        actions.previewLocalFile
                                                      }
                                                      onDiscard={actionsMemo.discard}
                                                      onExitReplyThread={
                                                        closeReplyThread
                                                      }
                                                      onRetry={actionsMemo.retry}
                                                      outgoingLaunches={
                                                        outgoingLaunches
                                                      }
                                                      replyThread={replyThread}
                                                      revealMessageHandle={
                                                        revealMessageHandleRef
                                                      }
                                                      revealTurnHandle={
                                                        revealTurnHandleRef
                                                      }
                                                      workspaceId={threadWorkspaceId}
                                                    />
                                                  </MediaLandingContext.Provider>
                                                </RouterThreadBarContext.Provider>
                                                {threadHost?.kind === "home" ? (
                                                  <HomeRouterThreadSidebar
                                                    onRevealRoot={revealThreadRoot}
                                                    rowProps={threadRowProps}
                                                    surfaceActive={surfaceActive}
                                                  />
                                                ) : null}
                                              </MiniAppDraftContext.Provider>
                                            </MiniAppTaskContext.Provider>
                                          </AgentBrowserRequestContext.Provider>
                                        </AgentRequestCardsContext.Provider>
                                      </TaskTurnFailureContext.Provider>
                                    </TaskRunSwitchContext.Provider>
                                  </ThreadWorkerNameContext.Provider>
                                </ThreadWorkerSessionsContext.Provider>
                              </ThreadWorkerVendorContext.Provider>
                            </QuestionCardAttachmentsContext.Provider>
                          </QuestionCardActionsContext.Provider>
                        </DynamicUiDraftContext.Provider>
                      </DynamicUiLinkMenuContext.Provider>
                    </DynamicUiLinkContext.Provider>
                  </ProactiveReceiptContext.Provider>
                </ChatTaskCardsContext.Provider>
              </InlineTaskLinkAdapterProvider>
            </MarkdownStreamLinkDecoratorContext.Provider>
          </>
        )}
        <div className="comma-chat-composer-zone">
          <div
            className="comma-chat-composer-frame"
            {...(variant === "home"
              ? { "aria-label": messages.shell_ai_input(), role: "group" }
              : {})}
          >
            <div className="comma-composer-mode-slot" ref={setComposerModeHost} />
            <ComposerDocks widgetMode={widgetMode}>
              {showTaskDock ? (
                <ChatTaskDock
                  closeReplyThread={closeReplyThread}
                  conversationId={conversationId}
                  groupId={threadGroupId}
                  includeWorkspaceReviewTasks={variant === "home"}
                  labelCatalog={isTask ? undefined : labelCatalog}
                  messages={state.messages}
                  onDismissQuestion={handleDismissQuestion}
                  openReplyThread={openMessageReplyThread}
                  replyRootId={threadHost ? hostRootId : replyThread?.rootId}
                  replyTouched={
                    threadHost
                      ? hostSeq !== undefined && hostTouched === hostSeq
                      : replyThreadTouched
                  }
                  requests={allLiveAgentRequests}
                  revealMessageHandle={revealMessageHandleRef}
                  revealTurnHandle={revealTurnHandleRef}
                  surfaceActive={surfaceActive}
                  taskLinkAdapter={resolvedInlineTaskLinkAdapter}
                  threadsEnabled={threadHost !== undefined}
                  threadsFolded={threadHost?.folded === true}
                  workspaceId={threadWorkspaceId}
                />
              ) : null}
              <CreditWarningToast
                workspaceId={workspaceId}
                active={surfaceActive && !isArchived}
              />
              {codingTarget ? (
                <CodingPullRequestPrompt
                  branch={sandboxBranch}
                  coding={codingTarget}
                  due={pullRequestDue}
                  // Another Task's changes never show while this one's are read.
                  key={codingTarget.taskId}
                  working={taskAgentWorking}
                />
              ) : null}
              {draftDocLink.link && taskGroupId && taskConversationId ? (
                <DocImportPrompt
                  conversationId={taskConversationId}
                  groupId={taskGroupId}
                  key={draftDocLink.link.url}
                  link={draftDocLink.link}
                  onDismiss={draftDocLink.dismiss}
                  onImported={() =>
                    noteDocSnapshotChange(taskGroupId, taskConversationId)
                  }
                />
              ) : null}
            </ComposerDocks>
            <SourcedComposer
              controlCommandsEnabled={state.conversation?.kind === "user_chat"}
              dictationScopeKey={conversationId}
              disabled={unboundComposerDisabled}
              draftSource={draftSource}
              suggestion={isArchived ? undefined : suggestionItems[0]?.prompt}
              onAcceptSuggestion={clearSuggestions}
              draftAttachments={state.draftAttachments}
              draftFiles={draftFiles}
              draftQuotes={draftQuotes}
              draftSnippets={draftSnippets}
              stagedAttachments={selectionAttachments}
              fill={composerFill}
              {...(handleAttachFiles ? { onAttachFiles: handleAttachFiles } : {})}
              {...(actions.pickAttachments
                ? { onPickAttachments: actions.pickAttachments }
                : {})}
              {...(actions.previewLocalFile
                ? { onPreviewLocalFile: actions.previewLocalFile }
                : {})}
              mentionScope={mentionScope}
              modeHost={composerModeHost}
              widgetMode={widgetMode}
              workerMention={togetherRole !== undefined}
              onDraftChange={actions.setDraft}
              onRemoveAttachment={actions.removeAttachment}
              onExpandSnippet={expandDraftSnippet}
              onPasteSnippet={pasteDraftSnippet}
              onRemoveQuote={removeDraftQuote}
              onRemoveSnippet={removeDraftSnippet}
              onRetryAttachment={actions.retryAttachment}
              onSend={handleSend}
              showVoiceButton={!isArchived}
              keepAttachSlot={variant === "home"}
              {...(showHomeStarterControls
                ? {
                    placeholder: messages.home_prompt_placeholder(),
                    sendLabel: messages.common_send(),
                  }
                : {})}
              {...(composerPresentation?.placeholder
                ? { placeholder: composerPresentation.placeholder }
                : {})}
              {...(replyThread
                ? { placeholder: messages.chat_composer_placeholder() }
                : {})}
              {...(togetherRole
                ? {
                    // A Task together: the Worker answers when named, and a done one is the host's to reopen.
                    placeholder: !togetherDone
                      ? messages.people_composer_together()
                      : togetherRole === "host"
                        ? messages.people_composer_done_host()
                        : shownTaskStatus === "cancelled"
                          ? messages.people_composer_cancelled_member()
                          : messages.people_composer_done_member(),
                  }
                : {})}
              size="small"
              skills={skills}
              submitDisabled={
                unboundComposerDisabled || unboundSubmitDisabled || anyFailedAttachment
              }
              {...(conversationDrop.dropEnabled
                ? { surfaceDropActive: conversationDrop.dropActive }
                : {})}
            />
            {composerPresentation?.feedback}
          </div>
        </div>
        <div className="app-sr-only" aria-live="polite">
          {state.pending.some((pending) => pending.status === "failed") ? (
            messages.chat_failed()
          ) : replyAnnouncementId > 0 ? (
            <span key={replyAnnouncementId}>{messages.chat_new_reply()}</span>
          ) : (
            ""
          )}
        </div>
      </div>
    );

  const resolvedTaskPanelProps = taskPanelProps
    ? {
        ...taskPanelProps,
        browser:
          browser && browserKey
            ? { control: browser.control, open: browserOpen }
            : undefined,
      }
    : undefined;
  const browserTrigger =
    browser && browserKey ? (
      <AgentBrowserTrigger
        open={browserOpen}
        panelId={browserPanelId}
        onToggle={() => openAgentBrowser()}
      />
    ) : null;
  const browserPanel =
    browserPlace === "floating" && browser && browserKey && live && workspaceId ? (
      <FloatingAgentBrowser
        area={routeRef}
        browserKey={browserKey}
        headerOffsetKey={Boolean(syncPausedStatus)}
      >
        <AgentBrowserPanel
          key={browserKey}
          binding={browser}
          onRefresh={refreshBrowser}
          onClosed={() => {
            markAgentBrowserClosed(browserKey, browser.updated_at);
            setInlineBrowserOpen(undefined);
            setCollapsedRequestId(undefined);
            setAgentBrowserPlace(browserKey, "closed");
          }}
          id={browserPanelId}
          workspaceId={workspaceId}
          place="floating"
          canDock={Boolean(sidebar && taskConversationId)}
          onPlace={(place) => {
            if (
              place === "closed" &&
              (hasMatchingBrowserRequest || inlineBrowserOpenKey === browserKey)
            ) {
              const floatingEl = routeRef.current?.querySelector<HTMLElement>(
                "[data-agent-browser-floating]"
              );
              if (floatingEl) {
                recordAgentBrowserOrigin(
                  browserKey,
                  floatingEl.getBoundingClientRect()
                );
              }
            }
            setAgentBrowserPlace(browserKey, place);
          }}
        />
      </FloatingAgentBrowser>
    ) : null;

  return (
    <MediaMenuContext.Provider value={openImageMenu}>
      <ThreadRequestMessageIdContext.Provider value={findRequestMessageId}>
        <ThreadWhiteboardOpenContext.Provider value={handleOpenMediaInWhiteboard}>
          <section
            aria-label={homeSurfaceLabel ?? messages.chat_region()}
            className="comma-chat-route relative flex min-h-0 w-full min-w-0 flex-1 flex-col bg-main-panel-bg"
            data-variant={variant}
            onClickCapture={handleClickCapture}
            onContextMenuCapture={handleContextMenuCapture}
            onPointerCancel={longPress.onPointerCancel}
            onPointerDown={longPress.onPointerDown}
            onPointerMove={longPress.onPointerMove}
            onPointerUp={longPress.onPointerUp}
            ref={routeRef}
          >
            <OverlayBoundaryProvider boundaryRef={routeRef}>
              {live && variant !== "home" && threadGroupId && threadWorkspaceId ? (
                <HomeWidgetAnswers
                  conversationId={widgetMode.taskConversationId}
                  groupId={threadGroupId}
                  state={state}
                  workspaceId={threadWorkspaceId}
                />
              ) : null}
              {variant === "home" ? null : (
                <ContentHeader aria-busy={connecting} className="comma-chat-header">
                  <div
                    className="flex min-w-0 flex-1 items-center gap-sm"
                    data-task-header={isTask ? "true" : undefined}
                  >
                    {showTitleSkeleton ? (
                      <span
                        aria-hidden="true"
                        className="h-4 w-32 max-w-full rounded-md bg-quaternary motion-safe:animate-pulse"
                        data-testid="chat-title-loading"
                      />
                    ) : (
                      <h1 className="comma-chat-title">
                        {/* The placeholder giving way to the first title is no rename. */}
                        <TitleSwap
                          identity={resolvedTitle ? selectedConversationId : undefined}
                          text={title}
                        />
                      </h1>
                    )}
                    {syncPausedStatus}
                    {isTask &&
                    !connecting &&
                    variant === "route" &&
                    live &&
                    groupId &&
                    selectedConversationId &&
                    // A Task together is not shared publicly: it holds its members' words, which they did not publish.
                    !togetherTask &&
                    !togetherRole &&
                    !state.unsupported?.includes("share") ? (
                      <TaskShareButton
                        conversationId={selectedConversationId}
                        groupId={groupId}
                        status={taskStatus}
                        title={title}
                        updatedAt={presentation?.updated_at}
                        workspaceId={threadWorkspaceId}
                      />
                    ) : null}
                    {isTask && !showTaskPanel ? (
                      <div
                        className="comma-chat-task-meta flex shrink-0 items-center"
                        data-testid="task-conversation-meta"
                      >
                        {headerTaskStatus && taskStatusLabel ? (
                          <Badge
                            className="shrink-0 whitespace-nowrap border-0 bg-quaternary py-xxs pl-xs pr-md text-primary"
                            data-testid="task-conversation-status"
                            size="sm"
                          >
                            <span
                              aria-hidden
                              className="comma-icon-slot size-4 shrink-0 [&_svg]:size-4"
                            >
                              {taskStatusIcon(headerTaskStatus, {
                                loopStop: taskStop,
                                loopStanding: taskStanding,
                              })}
                            </span>
                            {taskStatusLabel}
                          </Badge>
                        ) : null}
                      </div>
                    ) : null}
                  </div>
                  {headerTrailing}
                  {!resolvedTaskPanelProps ? browserTrigger : null}
                  {variant !== "rail" && resolvedTaskPanelProps ? (
                    <TaskPanelToggle
                      fold={taskPanelFold}
                      panel={resolvedTaskPanelProps}
                      panelId={taskPanelId}
                    />
                  ) : null}
                </ContentHeader>
              )}

              {browserPanel}

              {variant === "home" ? (
                <HomeLayout>
                  {leadingPanel}
                  <div className="comma-home-chat">
                    {syncPausedStatus ? (
                      <div
                        data-agent-browser-header=""
                        className="flex h-11 shrink-0 items-center justify-end gap-sm px-xl"
                      >
                        {syncPausedStatus}
                      </div>
                    ) : null}
                    {conversationContent}
                  </div>
                  {trailingPanel}
                </HomeLayout>
              ) : (
                <TaskPanelBody
                  floatingActions={
                    variant === "rail" && onOpenPage ? (
                      <ShellIconButton
                        icon="expand"
                        label={messages.chat_task_open()}
                        onClick={onOpenPage}
                        testId="chat-open-page"
                      />
                    ) : undefined
                  }
                  floatingTrigger={variant === "rail"}
                  fold={taskPanelFold}
                  panel={resolvedTaskPanelProps}
                  panelId={taskPanelId}
                >
                  {conversationContent}
                </TaskPanelBody>
              )}
              {switchingRun && actions.setTaskRun ? (
                <TaskRunDialog
                  unsupported={state.unsupported}
                  onClose={() => setSwitchingRun(false)}
                  onSwitch={actions.setTaskRun}
                  run={state.taskRun}
                  workspaceId={threadWorkspaceId}
                />
              ) : null}
              <LinkContextMenu
                disabledActions={linkMenuDisabledActions}
                isOpen={isLinkMenuOpen}
                labels={linkMenuLabels}
                onAction={handleLinkMenuAction}
                onOpenChange={handleLinkMenuOpenChange}
                pointerOffsets={linkMenuPointerOffsets}
                triggerRef={routeRef}
              />
              <SelectionActionBar
                actions={selectionActions}
                anchor={
                  isCopyMenuOpen || shareImageState.isOpen
                    ? null
                    : (selectionQuote?.anchor ?? null)
                }
                ariaLabel={messages.chat_selection_menu()}
                direction={selectionQuote?.direction ?? "none"}
                {...(selectionReply ? { reply: selectionReply } : {})}
              />
              <CopyContextMenu
                isOpen={isCopyMenuOpen}
                disabledActions={copyMenuDisabledActions}
                labels={copyMenuLabels}
                onAction={handleCopyMenuAction}
                onOpenChange={handleCopyMenuOpenChange}
                pointerOffsets={copyMenuPointerOffsets}
                triggerRef={routeRef}
              />
              <TextShareImageDialog
                isOpen={shareImageState.isOpen}
                onClose={() =>
                  setShareImageState((current) => ({ ...current, isOpen: false }))
                }
                payload={shareImageState.payload}
                sourceTitle={shareSourceTitle}
              />
              {imageMenu}
            </OverlayBoundaryProvider>
          </section>
        </ThreadWhiteboardOpenContext.Provider>
      </ThreadRequestMessageIdContext.Provider>
    </MediaMenuContext.Provider>
  );
});

/**
 * The composer with its "@" panel's sources. Only the composer shows them, so
 * it subscribes to them itself: a Task list that moves renders the composer,
 * not the conversation around it.
 */
export const ComposerDocks = memo(function ComposerDocks({
  children,
  widgetMode,
}: {
  children: ReactNode;
  widgetMode: WidgetModeScope;
}) {
  const active = useWidgetModeActive(widgetMode);
  const [prevActive, setPrevActive] = useState(active);
  const [clipping, setClipping] = useState(active);

  if (prevActive !== active) {
    setPrevActive(active);
    const reducedMotion =
      typeof window !== "undefined" &&
      typeof window.matchMedia === "function" &&
      window.matchMedia("(prefers-reduced-motion: reduce)").matches;
    setClipping(active || !reducedMotion);
  }

  const handleTransitionEnd = useCallback(
    (event: React.TransitionEvent<HTMLDivElement>) => {
      if (event.target !== event.currentTarget) return;
      if (event.propertyName !== "grid-template-rows") return;
      if (!active) setClipping(false);
    },
    [active]
  );

  useEffect(() => {
    if (active || !clipping) return undefined;
    return uiClock.after(260, () => setClipping(false));
  }, [active, clipping]);

  return (
    <ComposerDocksVeiledContext.Provider value={active}>
      <div
        className="comma-chat-composer-docks"
        data-clipped={active || clipping ? "true" : undefined}
        data-veiled={active ? "true" : undefined}
        inert={active || undefined}
        onTransitionEnd={handleTransitionEnd}
      >
        <div className="comma-chat-composer-docks-inner">{children}</div>
      </div>
    </ComposerDocksVeiledContext.Provider>
  );
});

const SourcedComposer = memo(function SourcedComposer({
  mentionScope,
  widgetMode,
  ...props
}: Omit<ComponentProps<typeof Composer>, "command" | "mentionSources" | "mode"> & {
  mentionScope: Parameters<typeof useComposerMentionSources>[0];
  widgetMode: WidgetModeScope;
}) {
  const mentionSources = useComposerMentionSources(mentionScope);
  const widget = useWidgetMode(widgetMode, props);
  return <Composer {...props} {...widget} mentionSources={mentionSources} />;
});

/** The waiting card's share: the proposals of a reply it watches for, none yet. */
const noLabelProposals: readonly CommaTaskLabelProposal[] = [];

let chatOutgoingLaunchSequence = 0;

function nextChatOutgoingLaunchId() {
  chatOutgoingLaunchSequence += 1;
  return chatOutgoingLaunchSequence;
}

function measureChatComposer(root: HTMLElement | null) {
  const composer = root?.querySelector<HTMLElement>(".comma-chat-composer");
  return measureOutgoingBubbleSource(composer);
}

/**
 * Builds the retry handler for a sync-warning toast outside `ConversationView`
 * so Sonner's toast history never retains the component's render scope or
 * detached DOM subtree after unmount.
 */
function createSyncWarningRetry(refresh: () => void, toastId: string) {
  let currentRefresh: (() => void) | undefined = refresh;
  return {
    deactivate() {
      currentRefresh = undefined;
    },
    onPress() {
      const run = currentRefresh;
      if (!run) return;
      try {
        run();
      } catch (error) {
        if (isStaleChatSessionError(error)) {
          toast.dismiss(toastId);
          return;
        }
        throw error;
      }
    },
  };
}
