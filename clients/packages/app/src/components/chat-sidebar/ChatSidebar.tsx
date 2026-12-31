import { openMiniAppRunLink } from "../../miniAppRunLink";
import { uiClock, type CancelUiTimer } from "@comma/ui/clock";
import { useApplicationMenu } from "../application-menu/useApplicationMenu";
import { useTaskSummary } from "../tasks/useTaskArchive";
import { taskLoopStoppedOnError, taskLoopTriggerType } from "../tasks/taskLoopLabels";
import { openUrlInExternalBrowser } from "../chat/thread/inline/linkActions";
import { Button } from "@comma/ui/components/Button";
import {
  BranchIcon,
  ConsoleSimpleIcon,
  GlobeIcon,
  MacbookIcon,
  PhoneDynamicIslandIcon,
  ShapesPlusXSquareCircleIcon,
  SquareGridCircleIcon,
} from "@comma/ui/components/icons";
import { DeviceScreenPanel } from "../remote-screen/DeviceScreenPanel";
import { screenName } from "../remote-screen/useScreenListing";
import { SidebarMiniApp } from "../apps/SidebarMiniApp";
import { miniAppWindowRoute, useMiniAppWindows } from "../apps/miniAppOpen";
import { taskStatusBucket, taskStatusIcon } from "@comma/ui/components/task-workspace";
import {
  RightSidebar,
  RightSidebarBrowserControlToolbar,
  RightSidebarBrowserToolbar,
  type RightSidebarTab,
} from "@comma/ui/components/right-sidebar";
import { FileTypeIcon } from "@comma/ui/components/file-type-icon";
import { appKeybindingKeycaps } from "@comma/ui/components/settings-shortcut";
import {
  type ToastText,
  claimToastObstructionRight,
  releaseToastObstructionRight,
  toast,
} from "@comma/ui/components/toast";
import {
  markNativeSurfaceHidden,
  markNativeSurfaceVisible,
  useNativeSurfaceSuppressed,
} from "@comma/ui/components/native-surface/nativeSurfaceSuppression";
import { messages as browserMessages } from "@comma/i18n";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import {
  getNativeBridge,
  type BrowserSidebarCornerRadii,
  type BrowserSidebarInspectResult,
  type BrowserSidebarInspectUnavailableCode,
  type BrowserSidebarPageMenuUnavailableCode,
  type BrowserSidebarState,
  type SurfaceBounds,
} from "@comma/native-bridge";
import { useNavigate } from "@tanstack/react-router";
import {
  useCallback,
  useEffect,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  type CSSProperties,
} from "react";
import { flushSync } from "react-dom";
import { useCall } from "@comma/core-client";
import { ShellIconButton } from "../ShellIconButton";
import {
  BrowserImportDialog,
  BrowserImportOffer,
  dismissBrowserImportOffer,
} from "../chat/BrowserImportDialog";
import { BrowserPasskeyDialog } from "../chat/BrowserPasskeyDialog";
import { commaChatSidebarMaxWidth, commaChatSidebarMinWidth } from "../shellGeometry";
import { useOptionalAppShortcutBinding } from "../shortcuts/commaAppShortcuts";
import {
  ConversationView,
  type ConversationViewActions,
} from "../chat/conversation/ConversationView";
import { type TasksFilterLink, useOpenTasksFilter } from "../tasks/taskChips";
import type { ChatConversationFile } from "@comma/chat-contract";
import type { AttachmentUploadInput, ResolvedConversationRef } from "@comma/core/chat";
import { useChatRegistry } from "../chat/ChatProvider";
import { useConversation } from "../chat/conversation/useConversation";
import { useWorkspaceSkills } from "../chat/useWorkspaceSkills";
import {
  activeSidebarChat,
  browserPageLabel,
  chatSidebarBrowserPageSessionId,
  chatSidebarHostKey,
  isPageSidebarHost,
  type ChatSidebarBrowserPage,
  type ChatSidebarConversationTarget,
  type ChatSidebarHost,
  type ChatSidebarSession,
  useChatSidebar,
  useChatSidebarActions,
  useChatSidebarOpen,
  useChatSidebarWidth,
} from "./ChatSidebarContext";
import { useStageDraftSelection } from "../chat/composer/draftSelections";
import { browserElementSelection } from "./browserElementInspection";
import { documentVersionsIn, FilePreviewPanel } from "./FilePreviewPanel";
import { sentPictures } from "./sentDocuments";
import {
  documentWindowOf,
  documentWindowRoute,
  openDocumentWindow,
} from "./documentWindow";
import type { ConversationFileSource } from "../../runtime-files/fileSources";
import { CodingChangesPanel } from "../chat/tasks/CodingChangesPanel";
import { DrivePreviewPanel } from "../drive/DrivePreviewPanel";
import {
  SessionHistoryPage,
  sessionParticipantName,
} from "../chat/session-history/SessionHistory";
import { useRouterDisplayName } from "../router-identity/RouterIdentityProvider";
import { useCommaClientSettings } from "../commaClientSettings";
import { useHomeSpacesEnabled } from "../homeSpacesFlag";
import { needsDesktopApp, requestDesktopApp } from "../DesktopAppPrompt";
import { StillfailPreviewPanel } from "./StillfailPreviewPanel";
import { DockedAgentBrowser } from "../chat/conversation/browser/DockedAgentBrowser";
import { setAgentBrowserPlace } from "../chat/conversation/browser/agentBrowserPlace";
import { MailPreviewPanel } from "./MailPreviewPanel";
import { LinkProviderIcon, providerFromHref } from "../links/linkPreviewCards";
import {
  isMailPreviewLink,
  isStillfailChatLink,
  parseSystemFileLink,
} from "../links/useLinkPreview";
import { AscPanel } from "../app-store-connect/AscPanel";
import { HomeWidgetPanel } from "../home/spaces/HomeWidgetPanel";
import { WhiteboardFlyPortal } from "../whiteboard/WhiteboardFlyPortal";
import { WhiteboardPanel } from "../whiteboard/WhiteboardPanel";
import { AscHandOffContext } from "../app-store-connect/AscKit";
import { AscNewTabSection } from "../app-store-connect/AscNewTabSection";
import { ascViewEntry } from "../app-store-connect/ascViews";
import { AppStoreConnectProviderLogo } from "@comma/ui/components/provider-brand-logos";
import { ScrollArea } from "@comma/ui/components/scroll-area";

const chatTabPrefix = "task:";
const chatTabId = (chat: ChatSidebarConversationTarget) =>
  `${chatTabPrefix}${chatSidebarHostKey(chat)}`;
/** Drive file ids share a tab namespace with browser page ids, so they carry a prefix. */
const fileTabPrefix = "file:";
const driveTabPrefix = "drive:";
const driveTabId = (fileId: string) => `${driveTabPrefix}${fileId}`;
const screenTabPrefix = "screen:";
const appTabPrefix = "app:";
const historyTabPrefix = "history:";
const stillfailTabPrefix = "stillfail:";
const agentBrowserTabPrefix = "agent-browser:";
const stillfailTabId = (previewId: string) => `${stillfailTabPrefix}${previewId}`;
const mailTabPrefix = "mail:";
const mailTabId = (previewId: string) => `${mailTabPrefix}${previewId}`;
const ascTabPrefix = "asc:";
const ascTabId = (pageId: string) => `${ascTabPrefix}${pageId}`;
const whiteboardTabPrefix = "board:";
/** One page at a time, so its tab has no id of its own. */
const widgetTabId = "widget:";
const whiteboardTabId = (boardId: string) => `${whiteboardTabPrefix}${boardId}`;
const historyTabId = (pageId: string) => `${historyTabPrefix}${pageId}`;
const changesTabPrefix = "changes:";
const changesTabId = (pageId: string) => `${changesTabPrefix}${pageId}`;
const driveFileIdFromTab = (tabId: string) =>
  tabId.startsWith(driveTabPrefix) ? tabId.slice(driveTabPrefix.length) : undefined;

/**
 * Strips query strings and fragments before persisting a browser URL into chat
 * history (takeover often ends on OAuth/2FA callback URLs with tokens).
 */
function sanitizeAgentControlReturnUrl(rawUrl: string | undefined): string | undefined {
  if (!rawUrl) return undefined;
  try {
    const parsed = new URL(rawUrl);
    if (parsed.protocol !== "http:" && parsed.protocol !== "https:") return undefined;
    return `${parsed.origin}${parsed.pathname}`;
  } catch {
    return undefined;
  }
}

export function ChatSidebar({
  maxWidth,
  primaryContentMinWidth,
}: {
  /**
   * Widest the sidebar may grow before the product route hits its minimum, as
   * of the last settled window size. The shell's CSS clamps the rendered width
   * live, so this bounds the drag and the keyboard only.
   */
  maxWidth?: number | undefined;
  /**
   * The product route's content minimum. The shell stylesheet yields the
   * sidebar's rendered width to it; it is scoped to the sidebar, the only
   * element that reads it, so a page switch restyles just this subtree.
   */
  primaryContentMinWidth?: number | undefined;
} = {}) {
  const navigate = useNavigate();
  const openTasksFilter = useOpenTasksFilter();
  return (
    <ChatSidebarSurface
      hostClampsRenderedWidth
      maxWidth={maxWidth}
      style={
        primaryContentMinWidth === undefined
          ? undefined
          : ({
              "--comma-primary-content-min-width": `${primaryContentMinWidth}px`,
            } as CSSProperties)
      }
      onOpenChat={(target) => {
        void navigate({
          params: target,
          to: "/tasks/$workspaceId/$groupId/$conversationId",
        });
      }}
      onOpenTasksFilter={openTasksFilter}
    />
  );
}

/** The shared sidebar can also be hosted by a standalone task window. */
export function ChatSidebarSurface({
  hostClampsRenderedWidth = false,
  maxWidth,
  minWidth = commaChatSidebarMinWidth,
  resizeEdge = "left",
  resizeHandleAppearance = "divider",
  resizeWidthMultiplier = 1,
  onWidthPreview,
  style,
  suppressNativeSurface = false,
  onOpenChat,
  onOpenTasksFilter,
}: {
  /** See `RightSidebar`: the host's CSS clamps the rendered width live. */
  hostClampsRenderedWidth?: boolean;
  maxWidth?: number | undefined;
  minWidth?: number;
  resizeEdge?: "left" | "right";
  resizeHandleAppearance?: "divider" | "invisible";
  resizeWidthMultiplier?: number;
  onWidthPreview?: ((width: number) => void) | undefined;
  style?: CSSProperties | undefined;
  suppressNativeSurface?: boolean;
  onOpenChat: (target: ChatSidebarConversationTarget) => void;
  onOpenTasksFilter?: ((filter: TasksFilterLink) => void) | undefined;
}) {
  const registry = useChatRegistry();
  const locale = useCommaLocale();
  const messages = useCommaMessages();
  const navigate = useNavigate();
  const routerName = useRouterDisplayName();
  const { settings } = useCommaClientSettings();
  const {
    activeHost,
    activeSession,
    addBrowserTab,
    closeBrowserPage,
    closeChat,
    closeDrivePreview,
    closeFilePreview,
    openFilePreview,
    selectFilePreview,
    closeHistoryPage,
    closeChangesPage,
    closeScreenPage,
    closeAppPage,
    closeStillfailPreview,
    closeMailPreview,
    closeAgentBrowser,
    closeAscPage,
    closeWhiteboard,
    closeWidgetPage,
    duplicateBrowserPage,
    getNativeBrowserCapacityBlockedEpoch,
    isOpen,
    toggleActive,
    nativeBrowserCapacityEpoch,
    nativeBrowserStates,
    openBrowser,
    openChat,
    openDrivePreview,
    openStillfailPreview,
    openMailPreview,
    openAscPage,
    recordNativeBrowserState,
    selectBrowserPage,
    selectChat,
    selectDrivePreview,
    selectHistoryPage,
    selectChangesPage,
    selectScreenPage,
    selectAppPage,
    selectStillfailPreview,
    selectMailPreview,
    selectAgentBrowser,
    selectAscPage,
    selectWhiteboard,
    selectWidgetPage,
    setTabPinned,
    trailingRef,
    updateBrowserPage,
    updateBrowserPageMetadata,
    updateStillfailPreviewTitle,
    updateMailPreviewTitle,
    updateWhiteboardTitle,
  } = useChatSidebar();
  // A full-window DOM overlay (dialog, media preview) holds this while open;
  // the native browser view composites above the DOM, so for the duration it
  // swaps itself for a frame-accurate DOM snapshot instead of painting over
  // (and stealing clicks from under) the overlay.
  const nativeSurfaceSuppressed = useNativeSurfaceSuppressed();
  const { setWidth, width } = useChatSidebarWidth();
  const resolvedMaxWidth = Math.max(minWidth, maxWidth ?? commaChatSidebarMaxWidth);
  const handleWidthChange = useCallback(
    (nextWidth: number) => setWidth(Math.min(nextWidth, resolvedMaxWidth)),
    [resolvedMaxWidth, setWidth]
  );
  // The stored width is the user's choice and survives a squeeze: rendering
  // and drag anchoring both go through the constrained width (min of stored
  // and the live maximum), so a narrow window clamps what shows without
  // rewriting what the user picked — widening hands their width straight
  // back. An effect here used to write the store down to the shrunken
  // maximum, which ratcheted the panel narrower with every deep resize.
  const [renderedSidebar, setRenderedSidebar] = useState<
    | {
        host: ChatSidebarHost;
        session: ChatSidebarSession;
      }
    | undefined
  >(() =>
    activeHost && activeSession
      ? { host: activeHost, session: activeSession }
      : undefined
  );
  const open = isOpen;

  useLayoutEffect(() => {
    if (activeHost && activeSession) {
      setRenderedSidebar({ host: activeHost, session: activeSession });
    }
  }, [activeHost, activeSession]);
  const displayedHost =
    activeHost && activeSession ? activeHost : renderedSidebar?.host;
  const displayedSession =
    activeHost && activeSession ? activeSession : renderedSidebar?.session;
  const activeChat = activeSidebarChat(displayedSession);
  // What a preview attaches to and reads its links in: the host's conversation, or on a page's host (People) the
  // Task open in the sidebar.
  const conversationHost =
    displayedHost && isPageSidebarHost(displayedHost) ? activeChat : displayedHost;
  const canSendBrowserInspection = Boolean(
    displayedHost &&
    displayedHost.workspaceId !== "__global__" &&
    displayedHost.conversationId !== "__global_browser__"
  );
  const inspectionConversation = useConversation(
    canSendBrowserInspection ? displayedHost?.workspaceId : undefined,
    canSendBrowserInspection ? displayedHost?.groupId : undefined,
    canSendBrowserInspection ? displayedHost?.conversationId : undefined
  );
  const inspectionChannel = inspectionConversation.channel;
  const distinctSubtaskHost =
    activeChat &&
    activeChat.workspaceId !== "__global__" &&
    (!displayedHost ||
      chatSidebarHostKey(activeChat) !== chatSidebarHostKey(displayedHost))
      ? activeChat
      : undefined;
  const subtaskReturnConversation = useConversation(
    distinctSubtaskHost?.workspaceId,
    distinctSubtaskHost?.groupId,
    distinctSubtaskHost?.conversationId
  );
  const agentControlReturnConversation = distinctSubtaskHost
    ? subtaskReturnConversation
    : canSendBrowserInspection
      ? inspectionConversation
      : undefined;
  // The versions of the document shown: each message of the conversation that carried a file of its name.
  const shownDocument = (displayedSession?.filePreviews ?? []).find(
    (preview) => preview.id === displayedSession?.activeFilePreviewId
  )?.source;
  const conversationMessages = inspectionConversation.state.messages;
  const documentVersions = useMemo(
    () =>
      shownDocument &&
      displayedHost &&
      shownDocument.conversationId === displayedHost.conversationId
        ? documentVersionsIn(conversationMessages, shownDocument)
        : undefined,
    [conversationMessages, displayedHost, shownDocument]
  );
  // The pictures the conversation's people sent: a document's own pictures are read from them, by their names.
  const documentPictures = useMemo(
    () => (documentVersions ? sentPictures(conversationMessages) : undefined),
    [conversationMessages, documentVersions]
  );
  // A document in a window of its own (desktop) says so on its tab and in its panel, as an app does.
  const shownDocumentWindow =
    shownDocument && displayedHost
      ? documentWindowRoute(documentWindowOf(displayedHost.workspaceId, shownDocument))
      : undefined;
  const selectDocumentVersion = useCallback(
    (source: ConversationFileSource) => {
      if (displayedHost) openFilePreview(displayedHost, source);
    },
    [displayedHost, openFilePreview]
  );
  // An Agent of the shown conversation is at work: the caret of the document it writes stays in the page.
  const documentWriterActive = (
    inspectionConversation.state.participantStatuses ??
    (inspectionConversation.state.participantStatus
      ? [inspectionConversation.state.participantStatus]
      : [])
  ).some((status) => status.state === "active");
  const sendInspection = inspectionConversation.send;
  // A picked element, with what the person wrote about it, waits in the chat's composer as an attachment: they pick
  // as many as they want, and send them from there.
  const stageSelection = useStageDraftSelection();
  const inspectedConversationId = canSendBrowserInspection
    ? displayedHost?.conversationId
    : undefined;
  const handleBrowserInspection = useCallback(
    (inspection: Extract<BrowserSidebarInspectResult, { status: "selected" }>) => {
      if (!stageSelection || !inspectedConversationId) {
        toast.error(() => messages.browser_not_ready());
        return;
      }
      if (!stageSelection(inspectedConversationId, browserElementSelection(inspection)))
        toast.warning(() => messages.chat_selections_full());
    },
    [inspectedConversationId, messages, stageSelection]
  );

  const attachPreviewImage = useCallback(
    (files: AttachmentUploadInput[]) => {
      if (!conversationHost) return;
      const attempt = registry.beginAttempt();
      return attempt
        .run(() => {
          const lease = attempt.retain(
            conversationHost.workspaceId,
            conversationHost.groupId,
            conversationHost.conversationId
          );
          lease.channel.attachFiles(files);
        })
        .finally(() => attempt.release());
    },
    [conversationHost, registry]
  );

  const attachPreviewConversationFiles = useCallback(
    (files: ChatConversationFile[]) => {
      if (!conversationHost) return;
      const attempt = registry.beginAttempt();
      return attempt
        .run(() =>
          attempt
            .retain(
              conversationHost.workspaceId,
              conversationHost.groupId,
              conversationHost.conversationId
            )
            .channel.attachConversationFiles?.(files)
        )
        .finally(() => attempt.release());
    },
    [conversationHost, registry]
  );

  const chats = displayedSession?.chats ?? [];
  const browserPages = displayedSession?.browserPages ?? [];
  const drivePreviews = displayedSession?.drivePreviews ?? [];
  const filePreviews = displayedSession?.filePreviews ?? [];
  const activeFilePreview =
    filePreviews.find(
      (preview) => preview.id === displayedSession?.activeFilePreviewId
    ) ?? filePreviews[0];
  const historyPages = settings.sessionHistoryEnabled
    ? (displayedSession?.historyPages ?? [])
    : [];
  const activeHistoryPage =
    historyPages.find((page) => page.id === displayedSession?.activeHistoryPageId) ??
    historyPages[0];
  const changesPages = displayedSession?.changesPages ?? [];
  const activeChangesPage =
    changesPages.find((page) => page.id === displayedSession?.activeChangesPageId) ??
    changesPages[0];
  const screenPages = displayedSession?.screenPages ?? [];
  const activeScreenPage =
    screenPages.find((page) => page.id === displayedSession?.activeScreenPageId) ??
    screenPages[0];
  const appPages = displayedSession?.appPages ?? [];
  const appWindows = useMiniAppWindows();
  const activeAppPage =
    appPages.find((page) => page.id === displayedSession?.activeAppPageId) ??
    appPages[0];
  const stillfailPreviews = displayedSession?.stillfailPreviews ?? [];
  const activeStillfailPreview =
    stillfailPreviews.find(
      (preview) => preview.id === displayedSession?.activeStillfailPreviewId
    ) ?? stillfailPreviews[0];
  const mailPreviews = displayedSession?.mailPreviews ?? [];
  const activeMailPreview =
    mailPreviews.find(
      (preview) => preview.id === displayedSession?.activeMailPreviewId
    ) ?? mailPreviews[0];
  const agentBrowsers = displayedSession?.agentBrowsers ?? [];
  const activeAgentBrowser =
    agentBrowsers.find((page) => page.id === displayedSession?.activeAgentBrowserId) ??
    agentBrowsers[0];
  const ascPages = displayedSession?.ascPages ?? [];
  const activeAscPage =
    ascPages.find((page) => page.id === displayedSession?.activeAscPageId) ??
    ascPages[0];
  const whiteboardPages = settings.whiteboardEnabled
    ? (displayedSession?.whiteboardPages ?? [])
    : [];
  const activeWhiteboardPage =
    whiteboardPages.find(
      (page) => page.id === displayedSession?.activeWhiteboardPageId
    ) ?? whiteboardPages[0];
  const widgetPage = displayedSession?.widgetPage;
  const activeBrowserPageId = displayedSession?.activeBrowserPageId;
  const activeBrowserPage =
    browserPages.find((page) => page.id === activeBrowserPageId) ?? browserPages[0];
  const activeDrivePreview =
    drivePreviews.find(
      (preview) => preview.id === displayedSession?.activeDrivePreviewId
    ) ?? drivePreviews[0];
  // A surface whose content has all been closed falls through to whatever the
  // session still holds, so the panel never renders empty beside live tabs.
  const requestedSurface = displayedSession?.activeSurface ?? "chat";
  const availableSurfaces = {
    chat: Boolean(activeChat),
    browser: browserPages.length > 0,
    drive: drivePreviews.length > 0,
    file: filePreviews.length > 0,
    history: historyPages.length > 0,
    screen: screenPages.length > 0,
    changes: changesPages.length > 0,
    app: appPages.length > 0,
    stillfail: stillfailPreviews.length > 0,
    mail: mailPreviews.length > 0,
    agentBrowser: agentBrowsers.length > 0,
    asc: ascPages.length > 0,
    whiteboard: whiteboardPages.length > 0,
    widget: widgetPage !== undefined,
  };
  const activeSurface = availableSurfaces[requestedSurface]
    ? requestedSurface
    : ((
        [
          "chat",
          "agentBrowser",
          "stillfail",
          "mail",
          "asc",
          "whiteboard",
          "widget",
          "app",
          "browser",
          "drive",
          "history",
          "changes",
          "file",
          "screen",
        ] as const
      ).find((surface) => availableSurfaces[surface]) ?? "chat");

  // App Store Connect work handed to the agent goes into the composer of the chat beside the sidebar in the same
  // workspace; the person reads it and sends it. Beside no chat or across workspaces, no button offers it.
  const ascChat =
    conversationHost &&
    conversationHost.workspaceId !== "__global__" &&
    conversationHost.conversationId !== "__global_browser__" &&
    (activeSurface !== "asc" ||
      Boolean(
        activeAscPage && conversationHost.workspaceId === activeAscPage.workspaceId
      ))
      ? conversationHost
      : undefined;
  const ascHandOff = useMemo(
    () =>
      ascChat
        ? async (text: string) => {
            const attempt = registry.beginAttempt();
            try {
              await attempt.run(() =>
                attempt
                  .retain(ascChat.workspaceId, ascChat.groupId, ascChat.conversationId)
                  .channel.prefillDraft(text)
              );
            } finally {
              attempt.release();
            }
          }
        : undefined,
    [ascChat, registry]
  );
  const activeTab =
    activeSurface === "file"
      ? `${fileTabPrefix}${activeFilePreview?.id ?? ""}`
      : activeSurface === "chat"
        ? activeChat
          ? chatTabId(activeChat)
          : ""
        : activeSurface === "agentBrowser"
          ? `${agentBrowserTabPrefix}${activeAgentBrowser?.id ?? ""}`
          : activeSurface === "stillfail"
            ? stillfailTabId(activeStillfailPreview?.id ?? "")
            : activeSurface === "mail"
              ? mailTabId(activeMailPreview?.id ?? "")
              : activeSurface === "asc"
                ? ascTabId(activeAscPage?.id ?? "")
                : activeSurface === "whiteboard"
                  ? whiteboardTabId(activeWhiteboardPage?.id ?? "")
                  : activeSurface === "widget"
                    ? widgetTabId
                    : activeSurface === "app"
                      ? `${appTabPrefix}${activeAppPage?.id ?? ""}`
                      : activeSurface === "screen"
                        ? `${screenTabPrefix}${activeScreenPage?.id ?? ""}`
                        : activeSurface === "history"
                          ? historyTabId(activeHistoryPage?.id ?? "")
                          : activeSurface === "changes"
                            ? changesTabId(activeChangesPage?.id ?? "")
                            : activeSurface === "drive"
                              ? driveTabId(activeDrivePreview?.id ?? "")
                              : (activeBrowserPage?.id ?? browserPages[0]?.id ?? "");

  const expandChat = () => {
    if (!activeChat) return;
    onOpenChat(activeChat);
  };
  const openChildChat = (conversationRef: ResolvedConversationRef) => {
    if (!displayedHost || conversationRef.kind !== "agent_task") return;
    openChat(displayedHost, {
      conversationId: conversationRef.conversationId,
      groupId: conversationRef.groupId,
      kind: "agent_task",
      title: conversationRef.title,
      workspaceId: activeChat?.workspaceId ?? displayedHost.workspaceId,
    });
  };
  const clearExitedContent = () => {
    if (!open) {
      setRenderedSidebar(undefined);
    }
  };
  const hostKey = displayedHost ? chatSidebarHostKey(displayedHost) : "";
  const kindOrderedTabs: RightSidebarTab[] = [
    ...chats.map((chat) => ({
      closable: true,
      icon: <SidebarTaskIcon target={chat} />,
      id: chatTabId(chat),
      label: chat.title?.trim() || messages.chat_ref_task(),
      panelId: "chat-sidebar-chat-panel",
    })),
    ...agentBrowsers.map((page) => ({
      closable: true,
      icon: <GlobeIcon className="size-4" />,
      id: `${agentBrowserTabPrefix}${page.id}`,
      label: messages.chat_browser_panel(),
      panelId: `chat-sidebar-agent-browser-panel-${page.id}`,
    })),
    ...filePreviews.map((preview) => ({
      closable: true,
      // A document's tab keeps the file's own icon, in a window of its own too: the panel says where it is.
      icon: (
        <FileTypeIcon
          className="size-4"
          fileName={preview.source.fileName}
          mimeType={preview.source.mimeType}
        />
      ),
      id: `${fileTabPrefix}${preview.id}`,
      label: preview.source.fileName,
      panelId: "chat-sidebar-file-panel",
    })),
    ...drivePreviews.map((preview) => ({
      closable: true,
      icon: <FileTypeIcon className="size-4" fileName={preview.name} />,
      id: driveTabId(preview.id),
      label: preview.name,
      panelId: `chat-sidebar-drive-panel-${preview.id}`,
    })),
    ...appPages.map((page) => ({
      closable: true,
      // A tab keeps its own icon while what it shows is in a window of its own: the panel says where it is.
      icon: <SquareGridCircleIcon className="size-4" />,
      id: `${appTabPrefix}${page.id}`,
      label: page.name,
      panelId: `chat-sidebar-app-panel-${page.id}`,
    })),
    ...screenPages.map((page) => ({
      closable: true,
      icon:
        page.screen || page.target === "models" ? (
          <PhoneDynamicIslandIcon className="size-4" />
        ) : (
          <MacbookIcon className="size-4" />
        ),
      id: `${screenTabPrefix}${page.id}`,
      label: page.screen
        ? screenName(page.screen)
        : page.target === "models"
          ? messages.remote_screen_models_title()
          : page.apps.length
            ? page.apps.join(", ")
            : messages.remote_screen_tab(),
      panelId: `chat-sidebar-screen-panel-${page.id}`,
    })),
    ...historyPages.map((page) => ({
      closable: true,
      id: historyTabId(page.id),
      label: `${messages.session_history_title()} · ${sessionParticipantName(page.participant, routerName, messages.chat_actor_worker())}`,
      panelId: `chat-sidebar-history-panel-${page.id}`,
    })),
    ...changesPages.map((page) => ({
      closable: true,
      icon: <BranchIcon className="size-4" />,
      id: changesTabId(page.id),
      label: page.branch
        ? `${messages.coding_changes()} · ${page.branch}`
        : messages.coding_changes(),
      panelId: `chat-sidebar-changes-panel-${page.id}`,
    })),
    ...stillfailPreviews.map((preview) => ({
      closable: true,
      icon: (
        <span className="flex size-4 items-center justify-center [&>svg]:size-4">
          <LinkProviderIcon source={{ appId: "stillfail", appName: "still.fail" }} />
        </span>
      ),
      id: stillfailTabId(preview.id),
      label: preview.title?.trim() || "still.fail",
      panelId: `chat-sidebar-stillfail-panel-${preview.id}`,
    })),
    ...mailPreviews.map((preview) => {
      const source = providerFromHref(preview.href);
      return {
        closable: true,
        icon: (
          <span className="flex size-4 items-center justify-center [&>svg]:size-4">
            <LinkProviderIcon source={source} />
          </span>
        ),
        id: mailTabId(preview.id),
        label:
          preview.title?.trim() || source?.appName || messages.mail_preview_label(),
        panelId: `chat-sidebar-mail-panel-${preview.id}`,
      };
    }),
    ...ascPages.map((page) => {
      if (page.view) {
        const entry = ascViewEntry(page.view);
        return {
          closable: true,
          icon: <entry.Icon className="size-4" />,
          id: ascTabId(page.id),
          label: entry.title(messages),
          panelId: `chat-sidebar-asc-panel-${page.id}`,
        };
      }
      return {
        closable: true,
        icon: (
          <span className="flex size-4 items-center justify-center [&>svg]:size-4">
            <AppStoreConnectProviderLogo />
          </span>
        ),
        id: ascTabId(page.id),
        label: messages.asc_title(),
        panelId: `chat-sidebar-asc-panel-${page.id}`,
      };
    }),
    ...(widgetPage
      ? [
          {
            closable: true,
            icon: <SquareGridCircleIcon className="size-4" />,
            id: widgetTabId,
            label: widgetPage.widget.title?.trim() || messages.home_widget_menu(),
            panelId: "chat-sidebar-widget-panel",
          },
        ]
      : []),
    ...whiteboardPages.map((page) => ({
      closable: true,
      icon: <ShapesPlusXSquareCircleIcon className="size-4" />,
      id: whiteboardTabId(page.id),
      label: page.title?.trim() || messages.whiteboard_default_title(),
      panelId: `chat-sidebar-whiteboard-panel-${page.id}`,
    })),
    ...browserPages.map((page) => ({
      closable: true,
      duplicable: page.kind !== "terminal" && Boolean(page.url),
      icon:
        page.kind === "terminal" ? (
          <ConsoleSimpleIcon className="size-4" />
        ) : (
          <BrowserPageIcon favicon={page.favicon} />
        ),
      id: page.id,
      label:
        page.url || page.title?.trim()
          ? browserPageLabel(page, messages.chat_browser_new_tab())
          : messages.chat_browser_new_tab(),
      panelId: `chat-sidebar-browser-panel-${page.id}`,
    })),
  ];
  // Pinned tabs lead the strip in the order they were pinned; the rest keep
  // their places by kind.
  const pinnedTabIds = displayedSession?.pinnedTabIds ?? [];
  const sidebarTabs: RightSidebarTab[] = [
    ...pinnedTabIds.flatMap((tabId) => {
      const tab = kindOrderedTabs.find((candidate) => candidate.id === tabId);
      return tab ? [{ ...tab, pinned: true }] : [];
    }),
    ...kindOrderedTabs.filter((tab) => !pinnedTabIds.includes(tab.id)),
  ];
  const handleTabChange = (tabId: string) => {
    if (!displayedHost) return;
    if (tabId.startsWith(agentBrowserTabPrefix)) {
      selectAgentBrowser(displayedHost, tabId.slice(agentBrowserTabPrefix.length));
      return;
    }
    if (tabId.startsWith(fileTabPrefix)) {
      selectFilePreview(displayedHost, tabId.slice(fileTabPrefix.length));
      return;
    }
    if (tabId.startsWith(screenTabPrefix)) {
      selectScreenPage(displayedHost, tabId.slice(screenTabPrefix.length));
      return;
    }
    if (tabId.startsWith(appTabPrefix)) {
      selectAppPage(displayedHost, tabId.slice(appTabPrefix.length));
      return;
    }
    if (tabId.startsWith(historyTabPrefix)) {
      selectHistoryPage(displayedHost, tabId.slice(historyTabPrefix.length));
      return;
    }
    if (tabId.startsWith(changesTabPrefix)) {
      selectChangesPage(displayedHost, tabId.slice(changesTabPrefix.length));
      return;
    }
    if (tabId.startsWith(stillfailTabPrefix)) {
      selectStillfailPreview(displayedHost, tabId.slice(stillfailTabPrefix.length));
      return;
    }
    if (tabId.startsWith(mailTabPrefix)) {
      selectMailPreview(displayedHost, tabId.slice(mailTabPrefix.length));
      return;
    }
    if (tabId.startsWith(ascTabPrefix)) {
      selectAscPage(displayedHost, tabId.slice(ascTabPrefix.length));
      return;
    }
    if (tabId === widgetTabId) {
      selectWidgetPage(displayedHost);
      return;
    }
    if (tabId.startsWith(whiteboardTabPrefix)) {
      selectWhiteboard(displayedHost, tabId.slice(whiteboardTabPrefix.length));
      return;
    }
    if (tabId.startsWith(chatTabPrefix)) {
      selectChat(displayedHost, tabId.slice(chatTabPrefix.length));
      return;
    }
    const driveFileId = driveFileIdFromTab(tabId);
    if (driveFileId) {
      selectDrivePreview(displayedHost, driveFileId);
      return;
    }
    selectBrowserPage(displayedHost, tabId);
  };
  const handleTabClose = (tabId: string) => {
    if (!displayedHost) return;
    if (pinnedTabIds.includes(tabId)) setTabPinned(displayedHost, tabId, false);
    if (tabId.startsWith(agentBrowserTabPrefix)) {
      const id = tabId.slice(agentBrowserTabPrefix.length);
      // Closing the tab hides the browser; it keeps running for the agent.
      setAgentBrowserPlace(id, "closed");
      closeAgentBrowser(displayedHost, id);
      return;
    }
    if (tabId.startsWith(fileTabPrefix)) {
      closeFilePreview(displayedHost, tabId.slice(fileTabPrefix.length));
      return;
    }
    if (tabId.startsWith(screenTabPrefix)) {
      closeScreenPage(displayedHost, tabId.slice(screenTabPrefix.length));
      return;
    }
    if (tabId.startsWith(appTabPrefix)) {
      closeAppPage(displayedHost, tabId.slice(appTabPrefix.length));
      return;
    }
    if (tabId.startsWith(historyTabPrefix)) {
      closeHistoryPage(displayedHost, tabId.slice(historyTabPrefix.length));
      return;
    }
    if (tabId.startsWith(changesTabPrefix)) {
      closeChangesPage(displayedHost, tabId.slice(changesTabPrefix.length));
      return;
    }
    if (tabId.startsWith(stillfailTabPrefix)) {
      closeStillfailPreview(displayedHost, tabId.slice(stillfailTabPrefix.length));
      return;
    }
    if (tabId.startsWith(mailTabPrefix)) {
      closeMailPreview(displayedHost, tabId.slice(mailTabPrefix.length));
      return;
    }
    if (tabId.startsWith(ascTabPrefix)) {
      closeAscPage(displayedHost, tabId.slice(ascTabPrefix.length));
      return;
    }
    if (tabId === widgetTabId) {
      closeWidgetPage(displayedHost);
      return;
    }
    if (tabId.startsWith(whiteboardTabPrefix)) {
      closeWhiteboard(displayedHost, tabId.slice(whiteboardTabPrefix.length));
      return;
    }
    if (tabId.startsWith(chatTabPrefix)) {
      closeChat(displayedHost, tabId.slice(chatTabPrefix.length));
      return;
    }
    const driveFileId = driveFileIdFromTab(tabId);
    if (driveFileId) {
      closeDrivePreview(displayedHost, driveFileId);
      return;
    }
    closeBrowserPage(displayedHost, tabId);
  };

  useApplicationMenu([
    {
      id: "browser-new-tab",
      enabled: true,
      run: () => {
        if (displayedHost) addBrowserTab(displayedHost);
        else toggleActive();
      },
    },
    {
      id: "browser-close-tab",
      enabled: isOpen && Boolean(activeTab),
      run: () => {
        if (activeTab) handleTabClose(activeTab);
      },
    },
    ...(["browser-next-tab", "browser-previous-tab"] as const).map((id) => ({
      id,
      enabled: isOpen && sidebarTabs.length > 1,
      run: () => {
        const step = id === "browser-next-tab" ? 1 : -1;
        const index = sidebarTabs.findIndex((tab) => tab.id === activeTab);
        // Steps wrap around the strip, in the order it shows the tabs.
        const next =
          index === -1
            ? sidebarTabs.at(step === 1 ? 0 : -1)
            : sidebarTabs.at((index + step) % sidebarTabs.length);
        if (next) handleTabChange(next.id);
      },
    })),
  ]);
  return (
    <AscHandOffContext.Provider value={ascHandOff}>
      <WhiteboardFlyPortal />
      <RightSidebar
        activeTab={activeTab}
        ariaLabel={messages.chat_sidebar_label()}
        data-testid="chat-sidebar"
        onAddTab={
          displayedHost
            ? () => {
                addBrowserTab(displayedHost);
              }
            : undefined
        }
        hostClampsRenderedWidth={hostClampsRenderedWidth}
        maxWidth={resolvedMaxWidth}
        minWidth={minWidth}
        resizeEdge={resizeEdge}
        resizeHandleAppearance={resizeHandleAppearance}
        resizeWidthMultiplier={resizeWidthMultiplier}
        onWidthPreview={onWidthPreview}
        onExitComplete={clearExitedContent}
        onTabChange={handleTabChange}
        onTabClose={handleTabClose}
        onTabDuplicate={(tabId) => {
          if (displayedHost) duplicateBrowserPage(displayedHost, tabId);
        }}
        onTabPinnedChange={(tabId, pinned) => {
          if (displayedHost) setTabPinned(displayedHost, tabId, pinned);
        }}
        onWidthChange={handleWidthChange}
        open={open}
        ref={trailingRef}
        style={style}
        tabs={sidebarTabs}
        width={width}
      >
        {displayedHost && displayedSession ? (
          <>
            {browserPages.map((page) =>
              page.url ? (
                <BrowserSidebarPanel
                  key={page.id}
                  nativeCapacityBlockedAtEpoch={getNativeBrowserCapacityBlockedEpoch(
                    chatSidebarBrowserPageSessionId(hostKey, page.id)
                  )}
                  nativeCapacityEpoch={nativeBrowserCapacityEpoch}
                  nativeState={nativeBrowserStates.get(
                    chatSidebarBrowserPageSessionId(hostKey, page.id)
                  )}
                  onNativeStateChanged={recordNativeBrowserState}
                  onAgentControlReturned={({ tabId, url }) => {
                    if (agentControlReturnConversation?.channel) {
                      const safeUrl = sanitizeAgentControlReturnUrl(url);
                      const text = locale.startsWith("zh")
                        ? `我已将浏览器标签页（${tabId}${safeUrl ? `，当前页面：${safeUrl}` : ""}）的控制权交还给你，请先重新 snapshot 确认最新页面状态再继续。`
                        : `I've returned control of the browser tab (${tabId}${safeUrl ? `, current URL: ${safeUrl}` : ""}). Take a fresh snapshot before continuing.`;
                      agentControlReturnConversation.send(text, {
                        consumeDraft: false,
                      });
                    } else {
                      toast.info(() => messages.chat_browser_control_released());
                    }
                  }}
                  onInspectElement={
                    canSendBrowserInspection ? handleBrowserInspection : undefined
                  }
                  onPageMetadataChange={(patch) => {
                    updateBrowserPageMetadata(displayedHost, page.id, patch);
                  }}
                  page={page}
                  sessionId={chatSidebarBrowserPageSessionId(hostKey, page.id)}
                  suppressed={nativeSurfaceSuppressed || suppressNativeSurface}
                  visible={
                    open &&
                    activeSurface === "browser" &&
                    activeBrowserPage?.id === page.id
                  }
                />
              ) : activeSurface === "browser" && activeBrowserPage?.id === page.id ? (
                <BrowserNewTabPanel
                  key={page.id}
                  onSubmitUrl={(url) => {
                    updateBrowserPage(displayedHost, page.id, { url });
                  }}
                  page={page}
                />
              ) : null
            )}
            {open && activeSurface === "file" && activeFilePreview ? (
              <FilePreviewPanel
                key={activeFilePreview.id}
                annotationContext={
                  canSendBrowserInspection && inspectionChannel
                    ? {
                        scope: JSON.stringify(displayedHost),
                        onSend: (text, files) => {
                          if (files) {
                            sendInspection(text, { consumeDraft: false, files });
                          } else if (text.length <= 16000) {
                            sendInspection(text, { consumeDraft: false });
                          } else {
                            const bytes = new TextEncoder().encode(text);
                            sendInspection(messages.artifact_annotations_attached(), {
                              consumeDraft: false,
                              files: [
                                {
                                  bytes,
                                  name: "artifact-annotations.txt",
                                  size: bytes.byteLength,
                                },
                              ],
                            });
                          }
                        },
                      }
                    : undefined
                }
                source={activeFilePreview.source}
                versions={documentVersions}
                pictures={documentPictures}
                onSelectVersion={selectDocumentVersion}
                inWindow={
                  getNativeBridge().platform === "electron" &&
                  displayedHost.workspaceId !== "__global__"
                    ? {
                        windowId: shownDocumentWindow
                          ? appWindows.get(shownDocumentWindow)
                          : undefined,
                        onOpen: (from) =>
                          void openDocumentWindow(
                            documentWindowOf(
                              displayedHost.workspaceId,
                              activeFilePreview.source
                            ),
                            from
                          ),
                      }
                    : undefined
                }
                editConversationId={inspectedConversationId}
                shareable={
                  inspectionConversation.state.conversation?.kind === "agent_task" &&
                  !inspectionConversation.state.unsupported?.includes("share")
                }
                writer={
                  activeFilePreview.writer
                    ? { name: activeFilePreview.writer, active: documentWriterActive }
                    : undefined
                }
                panelId="chat-sidebar-file-panel"
                onAttachFiles={attachPreviewImage}
                onAttachConversationFiles={attachPreviewConversationFiles}
                onOpenBrowser={(url) => openBrowser(displayedHost, { url })}
              />
            ) : null}
            {open && activeSurface === "drive" && activeDrivePreview ? (
              <DrivePreviewPanel
                onAttachFiles={attachPreviewImage}
                onOpenBrowser={(url) => openBrowser(displayedHost, { url })}
                fileId={activeDrivePreview.id}
                key={activeDrivePreview.id}
                panelId={`chat-sidebar-drive-panel-${activeDrivePreview.id}`}
              />
            ) : null}
            {widgetPage ? (
              <section
                key={widgetPage.id}
                role="tabpanel"
                id="chat-sidebar-widget-panel"
                aria-label={
                  widgetPage.widget.title?.trim() || messages.home_widget_menu()
                }
                hidden={activeSurface !== "widget"}
                style={{ display: activeSurface === "widget" ? "flex" : "none" }}
                className="min-h-0 min-w-0 flex-1 flex-col"
              >
                <HomeWidgetPanel
                  onOpenLink={(url) => openBrowser(displayedHost, { url })}
                  page={widgetPage}
                />
              </section>
            ) : null}
            {whiteboardPages.map((page) => {
              const shown =
                activeSurface === "whiteboard" && activeWhiteboardPage?.id === page.id;
              return (
                <section
                  key={page.id}
                  role="tabpanel"
                  id={`chat-sidebar-whiteboard-panel-${page.id}`}
                  aria-label={page.title?.trim() || messages.whiteboard_default_title()}
                  hidden={!shown}
                  style={{ display: shown ? "flex" : "none" }}
                  className="min-h-0 min-w-0 flex-1 flex-col"
                >
                  <WhiteboardPanel
                    workspaceId={page.workspaceId}
                    groupId={page.groupId}
                    conversationId={page.conversationId}
                    boardId={page.boardId}
                    initialTitle={page.title}
                    isActive={open && shown}
                    onTitleChange={(nextTitle) =>
                      updateWhiteboardTitle(displayedHost, page.id, nextTitle)
                    }
                  />
                </section>
              );
            })}
            {ascPages.map((page) => {
              const shown = activeSurface === "asc" && activeAscPage?.id === page.id;
              return (
                <section
                  key={page.id}
                  role="tabpanel"
                  id={`chat-sidebar-asc-panel-${page.id}`}
                  aria-label={
                    page.view
                      ? ascViewEntry(page.view).title(messages)
                      : messages.asc_title()
                  }
                  hidden={!shown}
                  style={{ display: shown ? "flex" : "none" }}
                  className="min-h-0 min-w-0 flex-1 flex-col"
                >
                  {page.view ? (
                    <AscPanel
                      active={open && shown}
                      onOpenTask={(task) =>
                        openChat(displayedHost, {
                          ...task,
                          kind: "agent_task",
                          workspaceId: page.workspaceId,
                        })
                      }
                      view={page.view}
                      workspace={page.workspaceId}
                    />
                  ) : open && shown ? (
                    <ScrollArea className="comma-asc-canvas min-h-0 flex-1">
                      <div className="mx-auto flex w-full max-w-[640px] flex-col gap-2xl px-lg pb-4xl pt-lg">
                        <AscNewTabSection
                          installedIn={page.workspaceId}
                          onOpen={(view, workspaceId) =>
                            openAscPage(displayedHost, { view, workspaceId })
                          }
                          onOpenPlugins={() => void navigate({ to: "/plugins" })}
                          onOpenTask={(task) =>
                            openChat(displayedHost, {
                              ...task,
                              kind: "agent_task",
                              workspaceId: page.workspaceId,
                            })
                          }
                        />
                      </div>
                    </ScrollArea>
                  ) : null}
                </section>
              );
            })}
            {appPages.map((page) => {
              const shown = activeSurface === "app" && activeAppPage?.id === page.id;
              return (
                <section
                  key={page.id}
                  role="tabpanel"
                  id={`chat-sidebar-app-panel-${page.id}`}
                  aria-label={page.name}
                  hidden={!shown}
                  style={{ display: shown ? "flex" : "none" }}
                  className="min-h-0 min-w-0 flex-1 flex-col"
                >
                  <SidebarMiniApp
                    host={displayedHost}
                    page={page}
                    windowId={appWindows.get(miniAppWindowRoute(page))}
                  />
                </section>
              );
            })}
            {screenPages.map((page) => {
              const shown =
                activeSurface === "screen" && activeScreenPage?.id === page.id;
              return (
                <section
                  key={page.id}
                  role="tabpanel"
                  id={`chat-sidebar-screen-panel-${page.id}`}
                  aria-label={messages.remote_screen_tab()}
                  hidden={!shown}
                  style={{ display: shown ? "flex" : "none" }}
                  className="min-h-0 min-w-0 flex-1 flex-col"
                >
                  <DeviceScreenPanel active={open && shown} page={page} />
                </section>
              );
            })}
            {historyPages.map((page) => (
              <section
                key={page.id}
                role="tabpanel"
                id={`chat-sidebar-history-panel-${page.id}`}
                aria-label={messages.session_history_title()}
                hidden={
                  activeSurface !== "history" || activeHistoryPage?.id !== page.id
                }
                style={{
                  display:
                    activeSurface === "history" && activeHistoryPage?.id === page.id
                      ? "flex"
                      : "none",
                }}
                className="min-h-0 min-w-0 flex-1 flex-col"
              >
                <SessionHistoryPage
                  groupId={page.groupId}
                  participant={page.participant}
                  active={
                    open &&
                    activeSurface === "history" &&
                    activeHistoryPage?.id === page.id
                  }
                />
              </section>
            ))}
            {changesPages.map((page) => {
              const shown =
                activeSurface === "changes" && activeChangesPage?.id === page.id;
              return (
                <section
                  key={page.id}
                  role="tabpanel"
                  id={`chat-sidebar-changes-panel-${page.id}`}
                  aria-label={messages.coding_changes()}
                  hidden={!shown}
                  style={{ display: shown ? "flex" : "none" }}
                  className="min-h-0 min-w-0 flex-1 flex-col"
                >
                  <CodingChangesPanel active={open && shown} page={page} />
                </section>
              );
            })}
            {stillfailPreviews.map((preview) => {
              const shown =
                activeSurface === "stillfail" &&
                activeStillfailPreview?.id === preview.id;
              return (
                <section
                  key={preview.id}
                  role="tabpanel"
                  id={`chat-sidebar-stillfail-panel-${preview.id}`}
                  aria-label={preview.title?.trim() || "still.fail"}
                  hidden={!shown}
                  style={{ display: shown ? "flex" : "none" }}
                  className="min-h-0 min-w-0 flex-1 flex-col"
                >
                  <StillfailPreviewPanel
                    active={open && shown}
                    onTitleChange={(nextTitle) =>
                      updateStillfailPreviewTitle(displayedHost, preview.id, nextTitle)
                    }
                    preview={preview}
                  />
                </section>
              );
            })}
            {agentBrowsers.map((page) => {
              const shown =
                activeSurface === "agentBrowser" && activeAgentBrowser?.id === page.id;
              // Only the tab shown streams its browser.
              return shown && open ? (
                <section
                  key={page.id}
                  role="tabpanel"
                  id={`chat-sidebar-agent-browser-panel-${page.id}`}
                  aria-label={messages.chat_browser_panel()}
                  className="flex min-h-0 min-w-0 flex-1 flex-col"
                >
                  <DockedAgentBrowser
                    page={page}
                    onClose={() => closeAgentBrowser(displayedHost, page.id)}
                  />
                </section>
              ) : null;
            })}
            {mailPreviews.map((preview) => {
              const shown =
                activeSurface === "mail" && activeMailPreview?.id === preview.id;
              return (
                <section
                  key={preview.id}
                  role="tabpanel"
                  id={`chat-sidebar-mail-panel-${preview.id}`}
                  aria-label={
                    preview.title?.trim()
                      ? preview.title
                      : messages.mail_preview_label()
                  }
                  hidden={!shown}
                  style={{ display: shown ? "flex" : "none" }}
                  className="min-h-0 min-w-0 flex-1 flex-col"
                >
                  <MailPreviewPanel
                    active={open && shown}
                    onTitleChange={(nextTitle) =>
                      updateMailPreviewTitle(displayedHost, preview.id, nextTitle)
                    }
                    preview={preview}
                  />
                </section>
              );
            })}
            {activeSurface === "chat" && activeChat ? (
              <ChatSidebarConversation
                key={chatSidebarHostKey(activeChat)}
                onOpenPage={expandChat}
                onOpenBrowser={(url) => {
                  const systemFile = parseSystemFileLink(url);
                  if (systemFile) {
                    openDrivePreview(displayedHost, {
                      id: systemFile.driveFileId,
                      name: systemFile.name,
                    });
                    return;
                  }
                  if (isStillfailChatLink(url)) {
                    openStillfailPreview(displayedHost, {
                      id: url.trim(),
                      href: url.trim(),
                      workspaceId: (conversationHost ?? displayedHost).workspaceId,
                    });
                    return;
                  }
                  if (isMailPreviewLink(url)) {
                    openMailPreview(displayedHost, {
                      id: url.trim(),
                      href: url.trim(),
                      workspaceId: (conversationHost ?? displayedHost).workspaceId,
                    });
                    return;
                  }
                  openBrowser(displayedHost, { url });
                }}
                onOpenConversationRef={openChildChat}
                onOpenTasksFilter={onOpenTasksFilter}
                surfaceActive={open}
                target={activeChat}
              />
            ) : null}
            {sidebarTabs.length === 0 ? (
              <ChatSidebarEmptyState
                onCreateBrowserTab={() => addBrowserTab(displayedHost)}
              />
            ) : null}
          </>
        ) : null}
      </RightSidebar>
    </AscHandOffContext.Provider>
  );
}

/** Window bar control for the Chat Sidebar; the bar owns its placement. */
export function ChatSidebarToggle() {
  const messages = useCommaMessages();
  const homeSpaces = useHomeSpacesEnabled();
  const isOpen = useChatSidebarOpen();
  const { toggleActive } = useChatSidebarActions();
  const rightSidebarShortcut = useOptionalAppShortcutBinding("toggle-right-sidebar");

  return (
    <ShellIconButton
      className="comma-chat-sidebar-toggle"
      expanded={isOpen}
      {...(homeSpaces ? { expandedIcon: "sidebar-right-filled" as const } : {})}
      icon={isOpen && !homeSpaces ? "sidebar-right-filled" : "layout-right"}
      label={messages.chat_browser_new_tab()}
      onClick={toggleActive}
      {...(rightSidebarShortcut
        ? { shortcut: appKeybindingKeycaps(rightSidebarShortcut) }
        : {})}
      testId="chat-sidebar-toggle"
    />
  );
}

function ChatSidebarEmptyState({
  onCreateBrowserTab,
}: {
  onCreateBrowserTab: () => void;
}) {
  const messages = useCommaMessages();

  return (
    <div
      className="flex min-h-0 flex-1 flex-col items-center justify-center gap-md px-xl text-center"
      data-testid="chat-sidebar-empty"
    >
      <GlobeIcon className="size-6 text-tertiary" />
      <div className="flex flex-col gap-xs">
        <span className="text-sm font-medium text-primary">
          {messages.chat_sidebar_empty_title()}
        </span>
        <span className="text-xs text-tertiary">
          {messages.chat_sidebar_empty_description()}
        </span>
      </div>
      <Button
        className="h-7 px-lg"
        hierarchy="secondary-gray"
        onPress={onCreateBrowserTab}
        size="medium"
      >
        {messages.chat_sidebar_new_browser_tab()}
      </Button>
    </div>
  );
}

function ChatSidebarConversation({
  onOpenTasksFilter,
  onOpenBrowser,
  onOpenConversationRef,
  onOpenPage,
  surfaceActive,
  target,
}: {
  onOpenTasksFilter?: ((filter: TasksFilterLink) => void) | undefined;
  /** Opens the Task on its own page, leaving the sidebar. */
  onOpenPage: () => void;
  onOpenBrowser: (url: string) => void;
  onOpenConversationRef: (conversationRef: ResolvedConversationRef) => void;
  surfaceActive: boolean;
  target: ChatSidebarConversationTarget;
}) {
  const messages = useCommaMessages();
  const call = useCall();
  const conversation = useConversation(
    target.workspaceId,
    target.groupId,
    target.conversationId
  );
  const skills = useWorkspaceSkills(target.workspaceId);
  // Depend on the stable per-channel action identities, not the conversation
  // object (whose identity changes on every state emit).
  const { acceptTaskReview, refresh, setTaskRun, setTaskStatus } = conversation;
  const actions = useMemo<ConversationViewActions>(
    () => ({
      acceptTaskReview,
      setTaskStatus,
      setTaskRun,
      setTaskLabels: async (labelIds) => {
        try {
          await call("taskLabels.assign", {
            group: target.groupId,
            conversation: target.conversationId,
            labels: [...labelIds],
          });
        } finally {
          await refresh();
        }
      },
      attachFiles: conversation.attachFiles,
      discard: conversation.discard,
      ...(conversation.pickAttachments
        ? { pickAttachments: conversation.pickAttachments }
        : {}),
      ...(conversation.previewLocalFile
        ? { previewLocalFile: conversation.previewLocalFile }
        : {}),
      older: conversation.older,
      readTaskActivity: conversation.readTaskActivity,
      refresh,
      removeAttachment: conversation.removeAttachment,
      retry: conversation.retry,
      retryAttachment: conversation.retryAttachment,
      answerQuestion: conversation.answerQuestion,
      send: conversation.send,
      setDraft: conversation.setDraft,
    }),
    [
      acceptTaskReview,
      setTaskStatus,
      setTaskRun,
      call,
      target.conversationId,
      target.groupId,
      conversation.attachFiles,
      conversation.discard,
      conversation.pickAttachments,
      conversation.previewLocalFile,
      conversation.older,
      conversation.readTaskActivity,
      refresh,
      conversation.removeAttachment,
      conversation.retry,
      conversation.retryAttachment,
      conversation.answerQuestion,
      conversation.send,
      conversation.setDraft,
    ]
  );

  return (
    <div
      aria-label={
        target.title
          ? messages.chat_sidebar_conversation({ title: target.title })
          : messages.chat_sidebar_child()
      }
      className="comma-chat-sidebar-chat"
      data-testid={`chat-sidebar-conversation-${target.conversationId}`}
      id="chat-sidebar-chat-panel"
      role="tabpanel"
    >
      <ConversationView
        actions={actions}
        live
        groupId={target.groupId}
        conversationId={target.conversationId}
        draftSource={conversation.draftSource}
        onOpenConversationRef={onOpenConversationRef}
        onOpenInCommaBrowser={onOpenBrowser}
        onOpenPage={onOpenPage}
        onOpenTasksFilter={onOpenTasksFilter}
        skills={skills}
        state={conversation.state}
        surfaceActive={surfaceActive}
        variant="rail"
        workspaceId={target.workspaceId}
      />
    </div>
  );
}

function browserInspectUnavailableMessage(code?: BrowserSidebarInspectUnavailableCode) {
  switch (code) {
    case "page_unavailable":
      return browserMessages.browser_inspect_page_unavailable();
    case "page_changed":
      return browserMessages.browser_inspect_page_changed();
    case "composer_unavailable":
      return browserMessages.browser_inspect_composer_unavailable();
    case "composer_activation_failed":
      return browserMessages.browser_inspect_composer_activation_failed();
    case "composer_closed":
      return browserMessages.browser_inspect_composer_closed();
    case "runtime_unavailable":
      return browserMessages.browser_inspect_runtime_unavailable();
    default:
      return browserMessages.browser_selection_failed();
  }
}

function browserPageMenuUnavailableMessage(
  code?: BrowserSidebarPageMenuUnavailableCode
) {
  switch (code) {
    case "runtime_unavailable":
      return browserMessages.browser_menu_runtime_unavailable();
    case "permissions_unreadable":
      return browserMessages.browser_permissions_unreadable();
    default:
      return browserMessages.browser_menu_unavailable();
  }
}

// Address/browser failures surface as a persistent error toast that clears
// itself once the address recovers; the toolbar input still turns red.
function useBrowserErrorToast(error: ToastText | undefined) {
  const toastId = useRef<string | number | undefined>(undefined);
  useEffect(() => {
    if (!error) {
      if (toastId.current !== undefined) {
        toast.dismiss(toastId.current);
        toastId.current = undefined;
      }
      return;
    }
    // Sonner dismisses on a later frame. Update a live error in place, and
    // allocate a fresh ID after recovery so an old dismissal cannot remove it.
    const nextToastId = toast.error(error, {
      duration: Number.POSITIVE_INFINITY,
      ...(toastId.current !== undefined ? { id: toastId.current } : {}),
      onClose: () => {
        if (toastId.current === nextToastId) toastId.current = undefined;
      },
      testId: "browser-error",
    });
    toastId.current = nextToastId === "" ? undefined : nextToastId;
  }, [error]);
  useEffect(
    () => () => {
      if (toastId.current !== undefined) {
        toast.dismiss(toastId.current);
        toastId.current = undefined;
      }
    },
    []
  );
}

function BrowserNewTabPanel({
  onSubmitUrl,
  page,
}: {
  onSubmitUrl: (url: string) => void;
  page: ChatSidebarBrowserPage;
}) {
  const [address, setAddress] = useState(page.url);
  const [addressError, setAddressError] = useState<ToastText>();
  useBrowserErrorToast(addressError);
  const messages = useCommaMessages();

  const submitAddress = () => {
    const url = normalizeBrowserAddress(address);
    if (!url) {
      setAddressError(() => () => messages.browser_address_invalid());
      return;
    }
    setAddressError(undefined);
    setAddress(url);
    onSubmitUrl(url);
  };

  return (
    <section
      aria-label={messages.settings_browser()}
      className="comma-chat-sidebar-browser"
      id={`chat-sidebar-browser-panel-${page.id}`}
      role="tabpanel"
    >
      <RightSidebarBrowserToolbar
        address={address}
        addressInvalid={Boolean(addressError)}
        addressPlaceholder={messages.asc_shell_browser_address()}
        canGoBack={false}
        canGoForward={false}
        disabled={false}
        loading={false}
        onAddressChange={setAddress}
        onAddressSubmit={submitAddress}
        onBack={() => undefined}
        onForward={() => undefined}
        onReload={() => undefined}
      />
      <div className="comma-chat-sidebar-browser-unavailable">
        <p>{messages.asc_shell_browser_empty()}</p>
      </div>
    </section>
  );
}

function BrowserSidebarPanel({
  nativeCapacityBlockedAtEpoch,
  nativeCapacityEpoch,
  nativeState,
  onAgentControlReturned,
  onNativeStateChanged,
  onInspectElement,
  onPageMetadataChange,
  page,
  sessionId,
  suppressed,
  visible,
}: {
  nativeCapacityBlockedAtEpoch?: number | undefined;
  nativeCapacityEpoch: number;
  nativeState?: BrowserSidebarState | undefined;
  onAgentControlReturned?:
    | ((context: { tabId: string; url?: string | undefined }) => void)
    | undefined;
  onNativeStateChanged: (
    state: BrowserSidebarState,
    capacityAttemptEpoch?: number | undefined
  ) => void;
  onInspectElement?:
    | ((
        inspection: Extract<BrowserSidebarInspectResult, { status: "selected" }>
      ) => void)
    | undefined;
  onPageMetadataChange: (
    patch: Partial<Pick<ChatSidebarBrowserPage, "title" | "url">>
  ) => void;
  page: ChatSidebarBrowserPage;
  sessionId: string;
  suppressed: boolean;
  visible: boolean;
}) {
  const bridge = getNativeBridge();
  const messages = useCommaMessages();
  const [browserUnavailable, setBrowserUnavailable] = useState(false);
  const updateAvailability = useCallback((available: boolean) => {
    setBrowserUnavailable(!available);
  }, []);
  const [browserState, setBrowserState] = useState<BrowserSidebarState>({
    ...(nativeState?.sessionId === sessionId
      ? nativeState
      : {
          active: false,
          available: bridge.platform === "electron",
          canGoBack: false,
          canGoForward: false,
          loading: false,
          url: page.url,
        }),
  });
  const [address, setAddress] = useState(page.url);
  const [addressError, setAddressError] = useState<ToastText>();
  const [editingAddress, setEditingAddress] = useState(false);
  const [inspecting, setInspecting] = useState(false);
  const [importOpen, setImportOpen] = useState(false);
  useBrowserErrorToast(
    addressError ??
      (browserState.available && browserState.reason
        ? browserState.reasonCode === "capacity"
          ? browserMessages.browser_waiting_for_tab
          : browserMessages.browser_load_failed
        : undefined)
  );
  const panelGenerationRef = useRef(0);
  const panelMountedRef = useRef(false);
  const panelRequestGenerationRef = useRef(0);
  const inspectionGenerationRef = useRef(0);
  const controlPendingRef = useRef(false);
  const onAgentControlReturnedRef = useRef(onAgentControlReturned);
  onAgentControlReturnedRef.current = onAgentControlReturned;
  const pageUrlRef = useRef(page.url);
  pageUrlRef.current = page.url;
  const nativeStateRef = useRef(nativeState);
  nativeStateRef.current = nativeState;
  const lastHandledReturnRevisionRef = useRef(
    nativeState?.sessionId === sessionId
      ? (nativeState.agentControlReturnRevision ?? 0)
      : 0
  );

  useLayoutEffect(() => {
    const generation = panelGenerationRef.current + 1;
    panelGenerationRef.current = generation;
    panelMountedRef.current = true;
    const currentNativeState = nativeStateRef.current;
    lastHandledReturnRevisionRef.current =
      currentNativeState?.sessionId === sessionId
        ? (currentNativeState.agentControlReturnRevision ?? 0)
        : 0;
    return () => {
      if (panelGenerationRef.current === generation) {
        panelMountedRef.current = false;
        panelGenerationRef.current += 1;
      }
    };
  }, [sessionId]);

  const isCurrentPanelGeneration = useCallback(
    (generation: number) =>
      panelMountedRef.current && panelGenerationRef.current === generation,
    []
  );

  const notifyAgentControlReturnIfNeeded = useCallback(
    (state: BrowserSidebarState) => {
      const revision = state.agentControlReturnRevision;
      if (
        typeof revision !== "number" ||
        revision <= lastHandledReturnRevisionRef.current
      ) {
        return;
      }
      lastHandledReturnRevisionRef.current = revision;
      onAgentControlReturnedRef.current?.({
        tabId: page.id,
        url: state.url ?? pageUrlRef.current,
      });
    },
    [page.id]
  );

  const publishBrowserState = useCallback(
    (state: BrowserSidebarState, capacityAttemptEpoch?: number | undefined) => {
      if (!panelMountedRef.current) {
        if (state.reasonCode === "capacity") {
          onNativeStateChanged(state, capacityAttemptEpoch);
        }
        return;
      }
      setBrowserState(state);
      onNativeStateChanged(state, capacityAttemptEpoch);
      updateAvailability(state.available);
      notifyAgentControlReturnIfNeeded(state);
    },
    [notifyAgentControlReturnIfNeeded, onNativeStateChanged, updateAvailability]
  );
  useEffect(() => {
    if (nativeState?.sessionId !== sessionId) return;
    setBrowserState(nativeState);
    updateAvailability(nativeState.available);
    notifyAgentControlReturnIfNeeded(nativeState);
  }, [nativeState, notifyAgentControlReturnIfNeeded, sessionId, updateAvailability]);
  useEffect(() => {
    if (!editingAddress && browserState.url) {
      setAddress(browserState.url);
    }
  }, [browserState.url, editingAddress]);
  useEffect(() => {
    if (!editingAddress) setAddress(page.url);
  }, [editingAddress, page.url]);

  const openExternal = () => {
    void openUrlInExternalBrowser(page.url).catch(() =>
      toast.error(() => messages.chat_open_browser_failed())
    );
  };

  const navigate = async (action: "back" | "forward" | "reload" | "stop") => {
    const panelGeneration = panelGenerationRef.current;
    const requestGeneration = panelRequestGenerationRef.current + 1;
    panelRequestGenerationRef.current = requestGeneration;
    try {
      const state = await bridge.browserSidebar.navigate({ action, sessionId });
      if (
        !isCurrentPanelGeneration(panelGeneration) ||
        panelRequestGenerationRef.current !== requestGeneration
      ) {
        return;
      }
      publishBrowserState(state);
    } catch {
      if (
        !isCurrentPanelGeneration(panelGeneration) ||
        panelRequestGenerationRef.current !== requestGeneration
      ) {
        return;
      }
      updateAvailability(false);
    }
  };
  const submitAddress = async () => {
    const url = normalizeBrowserAddress(address);
    if (!url) {
      setAddressError(() => () => messages.browser_address_invalid());
      return;
    }
    if (openMiniAppRunLink(url)) return;
    const panelGeneration = panelGenerationRef.current;
    const requestGeneration = panelRequestGenerationRef.current + 1;
    panelRequestGenerationRef.current = requestGeneration;
    setAddressError(undefined);
    setAddress(url);
    onPageMetadataChange({ url });
    try {
      const state = await bridge.browserSidebar.update({ sessionId, url });
      if (
        !isCurrentPanelGeneration(panelGeneration) ||
        panelRequestGenerationRef.current !== requestGeneration
      ) {
        return;
      }
      publishBrowserState(state);
    } catch {
      if (
        !isCurrentPanelGeneration(panelGeneration) ||
        panelRequestGenerationRef.current !== requestGeneration
      ) {
        return;
      }
      setAddressError(() => () => messages.browser_load_failed());
    }
  };
  const toggleInspection = async () => {
    const generation = inspectionGenerationRef.current + 1;
    inspectionGenerationRef.current = generation;
    if (inspecting) {
      setInspecting(false);
      await bridge.browserSidebar
        .inspect({ action: "cancel", sessionId })
        .catch(() => undefined);
      return;
    }

    setInspecting(true);
    try {
      // Each picked element goes to the chat's composer, and the page picks on: until the person leaves the mode
      // (the button again, or Escape on the page) or the page cannot be picked from.
      for (;;) {
        const result = await bridge.browserSidebar.inspect({
          action: "start",
          sessionId,
        });
        if (inspectionGenerationRef.current !== generation) return;
        if (result.status === "selected") {
          onInspectElement?.(result);
          continue;
        }
        if (result.status === "unavailable")
          toast.error(() => browserInspectUnavailableMessage(result.code));
        break;
      }
    } catch {
      if (inspectionGenerationRef.current !== generation) return;
      toast.error(() => messages.browser_selection_failed());
    } finally {
      if (inspectionGenerationRef.current === generation) setInspecting(false);
    }
  };

  useEffect(
    () => () => {
      inspectionGenerationRef.current += 1;
      void bridge.browserSidebar
        .inspect({ action: "cancel", sessionId })
        .catch(() => undefined);
    },
    [bridge.browserSidebar, sessionId]
  );

  const setAgentControl = async (action: "take" | "return") => {
    if (controlPendingRef.current) return;
    controlPendingRef.current = true;
    const panelGeneration = panelGenerationRef.current;
    try {
      const state = await bridge.browserSidebar.setAgentControl({
        action,
        sessionId,
      });
      if (!isCurrentPanelGeneration(panelGeneration)) return;
      publishBrowserState(state);
      if (
        action === "return" &&
        state.agentControlReturnRevision === undefined &&
        state.available &&
        state.active &&
        !state.agentControl
      ) {
        onAgentControlReturned?.({ tabId: page.id, url: state.url ?? page.url });
      }
    } catch {
      // Best-effort control handoff; Main remains authoritative on next state event.
    } finally {
      controlPendingRef.current = false;
    }
  };

  return (
    <section
      aria-label={messages.settings_browser()}
      className="comma-chat-sidebar-browser"
      data-visible={visible ? "true" : "false"}
      hidden={!visible}
      id={`chat-sidebar-browser-panel-${page.id}`}
      role="tabpanel"
    >
      {/* A terminal is not a page to browse: no address bar, no page menu, no sign-in import. */}
      {page.kind === "terminal" ? null : (
        <RightSidebarBrowserToolbar
          address={address}
          addressInvalid={Boolean(addressError)}
          canGoBack={Boolean(browserState.canGoBack)}
          canGoForward={Boolean(browserState.canGoForward)}
          disabled={!browserState.active}
          loading={Boolean(browserState.loading)}
          inspecting={inspecting}
          onAddressBlur={() => setEditingAddress(false)}
          onAddressChange={setAddress}
          onAddressFocus={() => setEditingAddress(true)}
          onAddressSubmit={() => {
            void submitAddress();
          }}
          onBack={() => {
            void navigate("back");
          }}
          onForward={() => {
            void navigate("forward");
          }}
          onInspect={
            onInspectElement
              ? () => {
                  void toggleInspection();
                }
              : undefined
          }
          onOpenExternal={openExternal}
          onPageMenu={
            bridge.platform === "electron"
              ? (anchor) => {
                  void bridge.browserSidebar
                    .showPermissions({ sessionId, anchor })
                    .then((result) => {
                      if (result.status === "unavailable")
                        toast.error(() =>
                          browserPageMenuUnavailableMessage(result.code)
                        );
                      else if (result.picked === "import-sign-ins") setImportOpen(true);
                      else if (result.picked === "open-external") openExternal();
                    })
                    .catch(() =>
                      toast.error(() => messages.browser_menu_unavailable())
                    );
                }
              : undefined
          }
          onReload={() => {
            void navigate("reload");
          }}
          onStop={() => {
            void navigate("stop");
          }}
        />
      )}
      {visible && browserState.active && browserState.passkey ? (
        <BrowserPasskeyDialog
          onDismiss={() => {
            void bridge.browserSidebar
              .dismissPasskey({ sessionId })
              .then(publishBrowserState)
              .catch(() => undefined);
          }}
          prompt={browserState.passkey}
        />
      ) : null}
      {bridge.platform === "electron" &&
      !browserUnavailable &&
      page.kind !== "terminal" ? (
        <BrowserImportOffer onImport={() => setImportOpen(true)} />
      ) : null}
      {importOpen ? (
        <BrowserImportDialog
          onClose={() => setImportOpen(false)}
          onImported={() => {
            dismissBrowserImportOffer();
            void navigate("reload");
          }}
        />
      ) : null}
      {page.kind !== "terminal" &&
      bridge.platform === "electron" &&
      browserState.agentControl &&
      browserState.agentControlOverlayUnavailable &&
      !suppressed ? (
        <RightSidebarBrowserControlToolbar
          agentControl={browserState.agentControl}
          disabled={!browserState.active}
          onReturnControl={() => {
            void setAgentControl("return");
          }}
          onTakeControl={() => {
            void setAgentControl("take");
          }}
          variant="inline"
        />
      ) : null}
      {bridge.platform === "electron" && !browserUnavailable ? (
        <div className="relative flex min-h-0 flex-1 flex-col">
          <NativeBrowserViewport
            closeBeforeOpenSessionIds={page.closeBeforeOpenSessionIds}
            nativeCapacityBlockedAtEpoch={nativeCapacityBlockedAtEpoch}
            nativeState={browserState}
            nativeCapacityEpoch={nativeCapacityEpoch}
            onStateChanged={publishBrowserState}
            onStateSettled={onNativeStateChanged}
            onAvailabilityChange={updateAvailability}
            sessionId={sessionId}
            tabId={page.id}
            suppressed={suppressed}
            navigationRevision={page.navigationRevision}
            url={page.url}
            visible={visible}
          />
          {page.kind !== "terminal" ? (
            <FloatingBrowserAgentControlBar
              agentControl={
                (!browserState.agentControlOverlayActive &&
                  !browserState.agentControlOverlayUnavailable) ||
                suppressed
                  ? browserState.agentControl
                  : undefined
              }
              disabled={!browserState.active}
              instant={
                suppressed ||
                Boolean(browserState.agentControlOverlayActive) ||
                Boolean(browserState.agentControlOverlayUnavailable)
              }
              onReturnControl={() => {
                void setAgentControl("return");
              }}
              onTakeControl={() => {
                void setAgentControl("take");
              }}
            />
          ) : null}
        </div>
      ) : (
        <BrowserUnavailable
          canOpenExternal={bridge.platform !== "electron"}
          url={page.url}
        />
      )}
    </section>
  );
}

function FloatingBrowserAgentControlBar({
  agentControl,
  disabled,
  instant,
  onReturnControl,
  onTakeControl,
}: {
  agentControl?: BrowserSidebarState["agentControl"] | undefined;
  disabled: boolean;
  instant: boolean;
  onReturnControl: () => void;
  onTakeControl: () => void;
}) {
  const [renderedControl, setRenderedControl] = useState<
    BrowserSidebarState["agentControl"] | undefined
  >(agentControl);
  const [shown, setShown] = useState(Boolean(agentControl && instant));
  const [animate, setAnimate] = useState(!instant);
  const motionRef = useRef<HTMLDivElement | null>(null);

  useLayoutEffect(() => {
    if (agentControl) {
      setRenderedControl(agentControl);
      if (instant) {
        setAnimate(false);
        setShown(true);
        return;
      }
      setAnimate(true);
      return uiClock.frame(() => {
        setShown(true);
      });
    }
    if (!renderedControl) return;
    if (instant) {
      setAnimate(false);
      setShown(false);
      setRenderedControl(undefined);
      return;
    }
    setAnimate(true);
    setShown(false);
  }, [agentControl, instant, renderedControl]);

  useEffect(() => {
    if (agentControl || !renderedControl || instant) return;
    let settled = false;
    const finish = () => {
      if (settled) return;
      settled = true;
      cancelFallback();
      motion?.removeEventListener("transitionend", onTransitionDone);
      motion?.removeEventListener("transitioncancel", onTransitionDone);
      setRenderedControl(undefined);
    };
    const onTransitionDone = (event: TransitionEvent) => {
      if (event.target === motion && event.propertyName === "opacity") {
        finish();
      }
    };
    const motion = motionRef.current;
    motion?.addEventListener("transitionend", onTransitionDone);
    motion?.addEventListener("transitioncancel", onTransitionDone);
    const cancelFallback = uiClock.after(200, finish);
    return () => {
      settled = true;
      cancelFallback();
      motion?.removeEventListener("transitionend", onTransitionDone);
      motion?.removeEventListener("transitioncancel", onTransitionDone);
    };
  }, [agentControl, instant, renderedControl]);

  if (!renderedControl) return null;
  const exiting = !agentControl;

  return (
    <div className="pointer-events-none absolute inset-x-0 bottom-4 z-10 flex justify-center px-lg">
      <div
        aria-hidden={exiting || undefined}
        className="comma-browser-agent-control-motion"
        data-animate={animate ? "true" : "false"}
        data-shown={shown ? "true" : "false"}
        inert={exiting || undefined}
        ref={motionRef}
      >
        <RightSidebarBrowserControlToolbar
          agentControl={renderedControl}
          className="pointer-events-auto"
          disabled={disabled || exiting}
          onReturnControl={onReturnControl}
          onTakeControl={onTakeControl}
          variant="floating"
        />
      </div>
    </div>
  );
}

function NativeBrowserViewport({
  closeBeforeOpenSessionIds,
  nativeCapacityBlockedAtEpoch,
  nativeCapacityEpoch,
  nativeState,
  onStateChanged,
  onStateSettled,
  onAvailabilityChange,
  sessionId,
  tabId,
  suppressed,
  navigationRevision,
  url,
  visible,
}: {
  closeBeforeOpenSessionIds?: string[] | undefined;
  nativeCapacityBlockedAtEpoch?: number | undefined;
  nativeCapacityEpoch: number;
  nativeState: BrowserSidebarState;
  onStateChanged: (
    state: BrowserSidebarState,
    capacityAttemptEpoch?: number | undefined
  ) => void;
  onStateSettled: (
    state: BrowserSidebarState,
    capacityAttemptEpoch?: number | undefined
  ) => void;
  onAvailabilityChange: (available: boolean) => void;
  sessionId: string;
  tabId: string;
  suppressed: boolean;
  navigationRevision: number;
  url: string;
  visible: boolean;
}) {
  const messages = useCommaMessages();
  const elementRef = useRef<HTMLDivElement | null>(null);
  const mountedRef = useRef(false);
  const mountedSessionIdRef = useRef(sessionId);
  const viewportGenerationRef = useRef(0);
  const openRequestGenerationRef = useRef(0);
  const openingRef = useRef(false);
  const openedRef = useRef(false);
  const openViewRef = useRef<() => boolean>(() => false);
  const capacityBlockedAttemptEpochRef = useRef<number | undefined>(
    nativeCapacityBlockedAtEpoch
  );
  const capacityBlockedRef = useRef(nativeState.reasonCode === "capacity");
  const nativeCapacityBlockedAtEpochRef = useRef(nativeCapacityBlockedAtEpoch);
  const nativeCapacityEpochRef = useRef(nativeCapacityEpoch);
  const recoveryAttemptedRef = useRef(false);
  const recoveryScheduledRef = useRef(false);
  const lastSubmittedNavigationRevisionRef = useRef(0);
  const requestedNavigationRef = useRef({
    closeBeforeOpenSessionIds: closeBeforeOpenSessionIds ?? [],
    navigationRevision,
    url,
  });
  const syncFrameRef = useRef<(() => void) | undefined>(undefined);
  // What the native view may show right now: the product says the panel is
  // displayed AND no full-window DOM overlay holds a suppression claim.
  const nativeVisible = visible && !suppressed;
  const nativeSurfaceId = `browser-sidebar:${sessionId}`;
  const visibleRef = useRef(nativeVisible);
  const [suppressionSnapshotUrl, setSuppressionSnapshotUrl] = useState<
    string | undefined
  >(undefined);
  const suppressionSnapshotUrlRef = useRef<string | undefined>(undefined);
  const suppressionSnapshotRef = useRef<HTMLImageElement>(null);
  const nativeVisibilityEpochRef = useRef(0);
  // The ref owns the resource independently of React state so unmount can
  // synchronously revoke it even though state updates no longer have an owner.
  const revokeSuppressionSnapshot = useCallback(() => {
    const previous = suppressionSnapshotUrlRef.current;
    suppressionSnapshotUrlRef.current = undefined;
    if (previous) URL.revokeObjectURL(previous);
  }, []);
  const clearSuppressionSnapshot = useCallback(() => {
    revokeSuppressionSnapshot();
    if (mountedRef.current) setSuppressionSnapshotUrl(undefined);
  }, [revokeSuppressionSnapshot]);
  const replaceSuppressionSnapshot = useCallback((objectUrl: string) => {
    const previous = suppressionSnapshotUrlRef.current;
    suppressionSnapshotUrlRef.current = objectUrl;
    if (previous && previous !== objectUrl) URL.revokeObjectURL(previous);
    setSuppressionSnapshotUrl(objectUrl);
  }, []);
  capacityBlockedRef.current = nativeState.reasonCode === "capacity";
  nativeCapacityBlockedAtEpochRef.current = nativeCapacityBlockedAtEpoch;
  nativeCapacityEpochRef.current = nativeCapacityEpoch;
  requestedNavigationRef.current = {
    closeBeforeOpenSessionIds: closeBeforeOpenSessionIds ?? [],
    navigationRevision,
    url,
  };
  visibleRef.current = nativeVisible;
  mountedSessionIdRef.current = sessionId;
  const requestRecovery = useCallback(() => {
    if (
      !mountedRef.current ||
      !visibleRef.current ||
      openingRef.current ||
      recoveryAttemptedRef.current ||
      recoveryScheduledRef.current
    ) {
      return;
    }
    recoveryScheduledRef.current = true;
    queueMicrotask(() => {
      recoveryScheduledRef.current = false;
      if (
        !mountedRef.current ||
        !visibleRef.current ||
        openingRef.current ||
        openedRef.current
      ) {
        return;
      }
      if (openViewRef.current()) {
        recoveryAttemptedRef.current = true;
      }
    });
  }, []);
  const reflectNativeState = useCallback(
    (state: BrowserSidebarState) => {
      openedRef.current = state.available && state.active;
      if (state.available && state.active && state.visible === true) {
        markNativeSurfaceVisible(nativeSurfaceId);
      } else if (!state.available || !state.active || state.visible === false) {
        markNativeSurfaceHidden(nativeSurfaceId);
      }
      if (openedRef.current) {
        openingRef.current = false;
        capacityBlockedAttemptEpochRef.current = undefined;
        recoveryAttemptedRef.current = false;
        onAvailabilityChange(true);
      } else if (!state.available) {
        onAvailabilityChange(false);
      } else if (state.reasonCode === "capacity") {
        capacityBlockedAttemptEpochRef.current ??=
          nativeCapacityBlockedAtEpochRef.current ?? nativeCapacityEpochRef.current;
        recoveryAttemptedRef.current = true;
      } else {
        requestRecovery();
      }
    },
    [nativeSurfaceId, onAvailabilityChange, requestRecovery]
  );
  const publishState = useCallback(
    (state: BrowserSidebarState, capacityAttemptEpoch?: number | undefined) => {
      reflectNativeState(state);
      onStateChanged(state, capacityAttemptEpoch);
    },
    [onStateChanged, reflectNativeState]
  );
  const isCurrentViewportGeneration = useCallback(
    (generation: number) =>
      mountedRef.current && viewportGenerationRef.current === generation,
    []
  );
  const isCurrentViewportIntent = useCallback(
    (
      viewportGeneration: number,
      requestIntent: { navigationRevision: number; url: string }
    ) =>
      isCurrentViewportGeneration(viewportGeneration) &&
      requestedNavigationRef.current.navigationRevision ===
        requestIntent.navigationRevision &&
      requestedNavigationRef.current.url === requestIntent.url,
    [isCurrentViewportGeneration]
  );
  const settleState = useCallback(
    (
      state: BrowserSidebarState,
      viewportGeneration: number,
      capacityAttemptEpoch?: number | undefined,
      requestIntent?: { navigationRevision: number; url: string } | undefined
    ) => {
      if (
        (requestIntent === undefined &&
          !isCurrentViewportGeneration(viewportGeneration)) ||
        (requestIntent !== undefined &&
          !isCurrentViewportIntent(viewportGeneration, requestIntent))
      ) {
        if (state.reasonCode === "capacity") {
          onStateSettled(state, capacityAttemptEpoch);
        }
        return false;
      }
      if (state.reasonCode === "capacity") {
        capacityBlockedAttemptEpochRef.current = capacityAttemptEpoch;
      }
      publishState(
        state,
        state.reasonCode === "capacity" ? capacityAttemptEpoch : undefined
      );
      return true;
    },
    [isCurrentViewportGeneration, isCurrentViewportIntent, onStateSettled, publishState]
  );
  const settleOpenState = useCallback(
    (
      state: BrowserSidebarState,
      viewportGeneration: number,
      requestGeneration: number,
      requestNavigationRevision: number,
      requestUrl: string,
      capacityAttemptEpoch: number
    ) => {
      if (
        !isCurrentViewportGeneration(viewportGeneration) ||
        openRequestGenerationRef.current !== requestGeneration ||
        requestedNavigationRef.current.navigationRevision !==
          requestNavigationRevision ||
        requestedNavigationRef.current.url !== requestUrl
      ) {
        if (state.reasonCode === "capacity") {
          onStateSettled(state, capacityAttemptEpoch);
        }
        return false;
      }
      return settleState(state, viewportGeneration, capacityAttemptEpoch);
    },
    [isCurrentViewportGeneration, onStateSettled, settleState]
  );

  // The native view paints above every DOM layer, so nothing in the DOM can
  // clip it: Main gives it exactly this slot's box and rounded corners.
  const readPlacement = useCallback(() => {
    const element = elementRef.current;
    if (!element) return undefined;
    const rect = element.getBoundingClientRect();
    if (rect.width < 1 || rect.height < 1) return undefined;
    // Read the live DOM width, including an uncommitted drag preview. Do not
    // capture shared width here: that used to reinstall observers every frame.
    const sidebar = element.closest<HTMLElement>(".comma-chat-sidebar");
    const liveWidth = Number.parseFloat(
      sidebar?.style.getPropertyValue("--comma-chat-sidebar-width") ?? ""
    );
    const width = Math.min(
      rect.width,
      Number.isFinite(liveWidth) ? liveWidth : rect.width
    );
    const bounds = enclosedViewBounds({
      bottom: rect.bottom,
      left: rect.right - width,
      right: rect.right,
      top: rect.top,
    });
    const cornerRadii = viewCornerRadii(element);
    return cornerRadii ? { bounds, cornerRadii } : { bounds };
  }, []);

  const syncBounds = useCallback(() => {
    if (!visibleRef.current) return;
    if (!openedRef.current) {
      requestRecovery();
      return;
    }
    const placement = readPlacement();
    if (!placement) return;
    const viewportGeneration = viewportGenerationRef.current;
    const requestIntent = requestedNavigationRef.current;
    void getNativeBridge()
      .browserSidebar.update({ ...placement, sessionId })
      .then((state) => settleState(state, viewportGeneration, undefined, requestIntent))
      .catch(() => {
        if (!isCurrentViewportIntent(viewportGeneration, requestIntent)) return;
        onAvailabilityChange(false);
      });
  }, [
    isCurrentViewportIntent,
    onAvailabilityChange,
    readPlacement,
    requestRecovery,
    sessionId,
    settleState,
  ]);

  const openView = useCallback(() => {
    if (openingRef.current || openedRef.current) return false;
    const placement = readPlacement();
    if (!placement) return false;
    openingRef.current = true;
    const openingViewportGeneration = viewportGenerationRef.current;
    const openingRequestGeneration = openRequestGenerationRef.current + 1;
    openRequestGenerationRef.current = openingRequestGeneration;
    const openingCapacityEpoch = nativeCapacityEpochRef.current;
    if (capacityBlockedRef.current) {
      capacityBlockedAttemptEpochRef.current = openingCapacityEpoch;
    }
    const openingIntent = requestedNavigationRef.current;
    lastSubmittedNavigationRevisionRef.current = openingIntent.navigationRevision;
    const openingVisible = visibleRef.current;
    if (openingVisible) markNativeSurfaceVisible(nativeSurfaceId);
    void getNativeBridge()
      .browserSidebar.open({
        ...placement,
        closeBeforeOpenSessionIds: openingIntent.closeBeforeOpenSessionIds,
        navigationRevision: openingIntent.navigationRevision,
        sessionId,
        tabId,
        url: openingIntent.url,
        visible: openingVisible,
      })
      .then(async (result) => {
        if (
          !isCurrentViewportGeneration(openingViewportGeneration) ||
          openRequestGenerationRef.current !== openingRequestGeneration ||
          requestedNavigationRef.current.navigationRevision !==
            openingIntent.navigationRevision ||
          requestedNavigationRef.current.url !== openingIntent.url
        ) {
          settleOpenState(
            result,
            openingViewportGeneration,
            openingRequestGeneration,
            openingIntent.navigationRevision,
            openingIntent.url,
            openingCapacityEpoch
          );
          // Cleanup already emitted this instance's hide, and a newer request
          // owns this mounted viewport. Neither may be overwritten by this reply.
          return;
        }
        openingRef.current = false;
        if (result.reasonCode === "capacity") {
          capacityBlockedAttemptEpochRef.current = openingCapacityEpoch;
        }
        if (result.available && result.active && !visibleRef.current) {
          openedRef.current = true;
          recoveryAttemptedRef.current = false;
          try {
            settleState(
              await getNativeBridge().browserSidebar.update({
                sessionId,
                visible: false,
              }),
              openingViewportGeneration,
              undefined,
              openingIntent
            );
          } catch {
            // The view will also be closed by cleanup if its owner disappears.
          } finally {
            if (!visibleRef.current) markNativeSurfaceHidden(nativeSurfaceId);
          }
        } else {
          const settled = settleOpenState(
            result,
            openingViewportGeneration,
            openingRequestGeneration,
            openingIntent.navigationRevision,
            openingIntent.url,
            openingCapacityEpoch
          );
          if (settled && result.available && result.active && visibleRef.current) {
            if (openingVisible) {
              syncBounds();
            } else {
              // The overlay left while this view opened hidden. The show sent
              // then found no opened view, so show it now.
              const shownPlacement = readPlacement();
              markNativeSurfaceVisible(nativeSurfaceId);
              void getNativeBridge()
                .browserSidebar.update({ ...shownPlacement, sessionId, visible: true })
                .then((state) =>
                  settleState(
                    state,
                    openingViewportGeneration,
                    undefined,
                    openingIntent
                  )
                )
                .catch(() => {
                  markNativeSurfaceHidden(nativeSurfaceId);
                  if (
                    !isCurrentViewportIntent(openingViewportGeneration, openingIntent)
                  ) {
                    return;
                  }
                  onAvailabilityChange(false);
                });
            }
          }
        }
        const requestedIntent = requestedNavigationRef.current;
        if (
          openedRef.current &&
          requestedIntent.navigationRevision !== openingIntent.navigationRevision
        ) {
          const latestPlacement = readPlacement();
          if (!latestPlacement) return;
          lastSubmittedNavigationRevisionRef.current =
            requestedIntent.navigationRevision;
          const latestViewportGeneration = viewportGenerationRef.current;
          const latestRequestGeneration = openRequestGenerationRef.current + 1;
          openRequestGenerationRef.current = latestRequestGeneration;
          const latestCapacityEpoch = nativeCapacityEpochRef.current;
          if (visibleRef.current) markNativeSurfaceVisible(nativeSurfaceId);
          void getNativeBridge()
            .browserSidebar.open({
              ...latestPlacement,
              closeBeforeOpenSessionIds: requestedIntent.closeBeforeOpenSessionIds,
              navigationRevision: requestedIntent.navigationRevision,
              sessionId,
              tabId,
              url: requestedIntent.url,
              visible: visibleRef.current,
            })
            .then((state) => {
              const settled = settleOpenState(
                state,
                latestViewportGeneration,
                latestRequestGeneration,
                requestedIntent.navigationRevision,
                requestedIntent.url,
                latestCapacityEpoch
              );
              if (settled && state.available && state.active && visibleRef.current) {
                syncBounds();
              }
            })
            .catch(() => {
              if (!openedRef.current) markNativeSurfaceHidden(nativeSurfaceId);
              if (
                !isCurrentViewportGeneration(latestViewportGeneration) ||
                openRequestGenerationRef.current !== latestRequestGeneration ||
                requestedNavigationRef.current.navigationRevision !==
                  requestedIntent.navigationRevision ||
                requestedNavigationRef.current.url !== requestedIntent.url
              ) {
                return;
              }
              onAvailabilityChange(false);
            });
        }
      })
      .catch(() => {
        if (!openedRef.current) markNativeSurfaceHidden(nativeSurfaceId);
        if (
          !isCurrentViewportGeneration(openingViewportGeneration) ||
          openRequestGenerationRef.current !== openingRequestGeneration ||
          requestedNavigationRef.current.navigationRevision !==
            openingIntent.navigationRevision ||
          requestedNavigationRef.current.url !== openingIntent.url
        ) {
          return;
        }
        openingRef.current = false;
        onAvailabilityChange(false);
      });
    return true;
  }, [
    isCurrentViewportGeneration,
    isCurrentViewportIntent,
    nativeSurfaceId,
    onAvailabilityChange,
    readPlacement,
    sessionId,
    tabId,
    settleOpenState,
    settleState,
    syncBounds,
  ]);
  openViewRef.current = openView;

  useEffect(() => {
    if (nativeState.sessionId !== sessionId) return;
    reflectNativeState(nativeState);
  }, [nativeState, reflectNativeState, sessionId]);

  useEffect(() => {
    if (
      nativeState.sessionId !== sessionId ||
      nativeState.reasonCode !== "capacity" ||
      !visible
    ) {
      return;
    }
    const blockedAt = capacityBlockedAttemptEpochRef.current;
    if (blockedAt === undefined || nativeCapacityEpoch <= blockedAt) return;
    recoveryAttemptedRef.current = false;
    requestRecovery();
  }, [nativeCapacityEpoch, nativeState, requestRecovery, sessionId, visible]);

  useLayoutEffect(() => {
    const viewportGeneration = viewportGenerationRef.current + 1;
    viewportGenerationRef.current = viewportGeneration;
    mountedRef.current = true;
    // A session-id replacement preserves component state but not the previous
    // native viewport's resource ownership. Its cleanup revoked the ref before
    // this setup, so mirror that empty owner before paint.
    if (!suppressionSnapshotUrlRef.current) {
      setSuppressionSnapshotUrl(undefined);
    }
    return () => {
      // Invalidate every capture/paint continuation before dropping its
      // resource. A capture that resolves after this point must do nothing.
      nativeVisibilityEpochRef.current += 1;
      if (viewportGenerationRef.current === viewportGeneration) {
        viewportGenerationRef.current += 1;
        mountedRef.current = false;
      }
      revokeSuppressionSnapshot();
      markNativeSurfaceHidden(nativeSurfaceId);
      openingRef.current = false;
      openedRef.current = false;
      capacityBlockedAttemptEpochRef.current = undefined;
      recoveryAttemptedRef.current = false;
      recoveryScheduledRef.current = false;
      if (syncFrameRef.current !== undefined) {
        syncFrameRef.current();
      }
      // React StrictMode replays layout-effect cleanup/setup for the same
      // mounted tree. Let the matching setup reclaim this exact native
      // session before hiding it; otherwise the transient cleanup stops the
      // first navigation and the next URL becomes the first history entry.
      queueMicrotask(() => {
        if (mountedRef.current && mountedSessionIdRef.current === sessionId) return;
        void getNativeBridge()
          .browserSidebar.update({ sessionId, visible: false })
          .catch(() => {});
      });
    };
  }, [nativeSurfaceId, revokeSuppressionSnapshot, sessionId]);

  useLayoutEffect(() => {
    const epoch = ++nativeVisibilityEpochRef.current;
    const currentEpoch = () => nativeVisibilityEpochRef.current === epoch;

    if (!nativeVisible) {
      if (!capacityBlockedRef.current) recoveryAttemptedRef.current = false;
      if (syncFrameRef.current !== undefined) {
        syncFrameRef.current();
        syncFrameRef.current = undefined;
      }
      if (openedRef.current) {
        const viewportGeneration = viewportGenerationRef.current;
        const requestIntent = requestedNavigationRef.current;
        const hide = () =>
          getNativeBridge()
            .browserSidebar.update({ sessionId, visible: false })
            .then((state) =>
              settleState(state, viewportGeneration, undefined, requestIntent)
            )
            .catch(() => {
              if (!isCurrentViewportIntent(viewportGeneration, requestIntent)) {
                return;
              }
              onAvailabilityChange(false);
            })
            .finally(() => {
              if (currentEpoch()) markNativeSurfaceHidden(nativeSurfaceId);
            });
        if (suppressed && visible) {
          // Hiding for a DOM overlay, with the panel still displayed: the
          // native view composites above the DOM, so first capture its frame,
          // commit the stand-in <img>, and only then hide — the region shows
          // identical pixels throughout instead of a blank.
          void getNativeBridge()
            .browserSidebar.capture({ sessionId })
            .then(async (capture) => {
              if (
                capture.status !== "ready" ||
                !currentEpoch() ||
                !mountedRef.current
              ) {
                return;
              }
              let installed = false;
              // Synchronous commit: the img is in the DOM before the hide IPC
              // below can leave this renderer. Recheck inside flushSync because
              // it may flush an already-pending unmount before this callback.
              flushSync(() => {
                if (!currentEpoch() || !mountedRef.current) return;
                replaceSuppressionSnapshot(
                  URL.createObjectURL(
                    new Blob([capture.pngImage as BlobPart], { type: "image/png" })
                  )
                );
                installed = true;
              });
              if (!installed) return;
              // A committed img can still be blank while Chromium decodes the
              // PNG. Keep the live view until this exact stand-in is drawable.
              await suppressionSnapshotRef.current?.decode();
              if (!currentEpoch() || !mountedRef.current) return;
              // Cross a paint boundary after decoding; a single rAF runs
              // before paint, so hiding from it can still reveal a blank frame.
              // A hidden (occluded) window pauses rAF and paints nothing
              // visible, so it does not wait.
              return new Promise<void>((resolve) => {
                let cancelFrame: CancelUiTimer | undefined;
                const done = () => {
                  document.removeEventListener("visibilitychange", onHidden);
                  cancelFrame?.();
                  resolve();
                };
                const onHidden = () => {
                  if (document.visibilityState === "hidden") done();
                };
                if (document.visibilityState === "hidden") {
                  done();
                  return;
                }
                document.addEventListener("visibilitychange", onHidden);
                cancelFrame = uiClock.frame(() => {
                  cancelFrame = uiClock.frame(done);
                });
              });
            })
            .catch(() => undefined)
            .then(() => (currentEpoch() ? hide() : undefined));
        } else {
          void hide();
        }
      } else if (visible && !capacityBlockedRef.current) {
        // The panel shows this page, but a full-window overlay holds it back
        // (a dialog, the command palette, a menu). Open the view hidden now so
        // the page loads: an agent's open-tab waits for that load, and the
        // overlay can stay up longer than the agent waits.
        openView();
      } else if (!openingRef.current) {
        markNativeSurfaceHidden(nativeSurfaceId);
      }
      return;
    }

    if (!capacityBlockedRef.current) openView();
    if (openedRef.current) {
      const viewportGeneration = viewportGenerationRef.current;
      const requestIntent = requestedNavigationRef.current;
      markNativeSurfaceVisible(nativeSurfaceId);
      void getNativeBridge()
        .browserSidebar.update({ sessionId, visible: true })
        .then((result) => {
          if (
            settleState(result, viewportGeneration, undefined, requestIntent) &&
            result.available &&
            result.active
          ) {
            syncBounds();
          }
          // The live view composites above the DOM again; the stand-in can go.
          if (currentEpoch()) clearSuppressionSnapshot();
        })
        .catch(() => {
          if (currentEpoch()) markNativeSurfaceHidden(nativeSurfaceId);
          if (!isCurrentViewportIntent(viewportGeneration, requestIntent)) return;
          onAvailabilityChange(false);
        });
    } else {
      clearSuppressionSnapshot();
    }
  }, [
    clearSuppressionSnapshot,
    isCurrentViewportIntent,
    nativeSurfaceId,
    nativeVisible,
    onAvailabilityChange,
    openView,
    replaceSuppressionSnapshot,
    sessionId,
    settleState,
    suppressed,
    syncBounds,
    visible,
  ]);

  useEffect(() => {
    if (
      !openedRef.current ||
      navigationRevision <= lastSubmittedNavigationRevisionRef.current
    ) {
      return;
    }
    const placement = readPlacement();
    if (!placement) return;
    lastSubmittedNavigationRevisionRef.current = navigationRevision;
    const viewportGeneration = viewportGenerationRef.current;
    const requestGeneration = openRequestGenerationRef.current + 1;
    openRequestGenerationRef.current = requestGeneration;
    const openingCapacityEpoch = nativeCapacityEpochRef.current;
    void getNativeBridge()
      .browserSidebar.open({
        ...placement,
        closeBeforeOpenSessionIds: closeBeforeOpenSessionIds ?? [],
        navigationRevision,
        sessionId,
        tabId,
        url,
        visible: visibleRef.current,
      })
      .then((state) =>
        settleOpenState(
          state,
          viewportGeneration,
          requestGeneration,
          navigationRevision,
          url,
          openingCapacityEpoch
        )
      )
      .catch(() => {
        if (
          !isCurrentViewportGeneration(viewportGeneration) ||
          openRequestGenerationRef.current !== requestGeneration ||
          requestedNavigationRef.current.navigationRevision !== navigationRevision ||
          requestedNavigationRef.current.url !== url
        ) {
          return;
        }
        onAvailabilityChange(false);
      });
  }, [
    closeBeforeOpenSessionIds,
    isCurrentViewportGeneration,
    navigationRevision,
    onAvailabilityChange,
    readPlacement,
    sessionId,
    tabId,
    settleOpenState,
    url,
  ]);

  // The native view composites above the whole renderer, so a toast raised
  // while it is showing — the browser's own error toasts included — would be
  // painted over rather than layered on top. Publish the slice of the window's
  // right edge it holds so the toast stack anchors clear of it, and let the
  // claim go the moment this view stops showing. Only a view Main has actually
  // opened obstructs anything; a blocked or failed one leaves DOM behind.
  const obstructsToasts =
    visible &&
    nativeState.sessionId === sessionId &&
    nativeState.available &&
    nativeState.active;

  const publishToastObstruction = useCallback(() => {
    const placement = obstructsToasts ? readPlacement() : undefined;
    if (!placement) {
      releaseToastObstructionRight(sessionId);
      return;
    }
    claimToastObstructionRight(sessionId, window.innerWidth - placement.bounds.x);
  }, [obstructsToasts, readPlacement, sessionId]);

  useEffect(() => {
    const element = elementRef.current;
    if (!element) return undefined;
    const syncSurface = () => {
      syncBounds();
      publishToastObstruction();
    };
    const scheduleSync = () => {
      if (syncFrameRef.current !== undefined) {
        syncFrameRef.current();
      }
      syncFrameRef.current = uiClock.frame(() => {
        syncFrameRef.current = undefined;
        syncSurface();
      });
    };
    const observer =
      typeof ResizeObserver === "undefined"
        ? undefined
        : new ResizeObserver(scheduleSync);
    const sidebar = element.closest(".comma-chat-sidebar");
    const surface = sidebar?.querySelector(":scope > .comma-chat-sidebar-surface");
    // The surface slides in by transform, which moves the view's box without
    // resizing it: place the native view again once the slide ends.
    const syncAfterSidebarTransition = (event: Event) => {
      const transition = event as TransitionEvent;
      if (event.target === surface && transition.propertyName === "transform") {
        scheduleSync();
      }
    };
    // The claim tracks the sidebar's own box rather than the viewport's: the
    // aside takes its width in one step as it opens and closes, while the
    // viewport keeps its own. Watching the aside also covers the widths a
    // `max-width` clamp gives it.
    const obstructionObserver =
      typeof ResizeObserver === "undefined"
        ? undefined
        : new ResizeObserver(publishToastObstruction);
    observer?.observe(element);
    if (sidebar) obstructionObserver?.observe(sidebar);
    sidebar?.addEventListener("transitionend", syncAfterSidebarTransition);
    sidebar?.addEventListener("transitioncancel", syncAfterSidebarTransition);
    window.addEventListener("resize", scheduleSync);
    window.addEventListener("scroll", scheduleSync, true);
    // Published here and not only on the next frame: a resize drag re-runs this
    // effect on every committed width, and the cleanup that ran just before it
    // dropped the claim, so a deferred republish would blink the toast stack
    // back to the window corner for a frame.
    publishToastObstruction();
    scheduleSync();
    return () => {
      observer?.disconnect();
      obstructionObserver?.disconnect();
      sidebar?.removeEventListener("transitionend", syncAfterSidebarTransition);
      sidebar?.removeEventListener("transitioncancel", syncAfterSidebarTransition);
      window.removeEventListener("resize", scheduleSync);
      window.removeEventListener("scroll", scheduleSync, true);
      releaseToastObstructionRight(sessionId);
    };
  }, [publishToastObstruction, sessionId, syncBounds]);

  return (
    <div
      aria-label={messages.browser_content()}
      className="comma-chat-sidebar-browser-viewport"
      ref={elementRef}
    >
      {suppressionSnapshotUrl ? (
        // Frame-accurate stand-in for the hidden native view while a
        // full-window DOM overlay is up; dimmed by the overlay's backdrop like
        // any other page content.
        <img
          alt=""
          className="comma-chat-sidebar-browser-snapshot"
          ref={suppressionSnapshotRef}
          src={suppressionSnapshotUrl}
        />
      ) : null}
    </div>
  );
}

/**
 * Layout puts the slot's edges on fractions of a pixel; a native view takes
 * whole pixels. Each edge snaps inward, so the view never covers what borders
 * the slot. Rounding the origin and the size apart put the view's right edge
 * a pixel past a slot that starts on a half pixel, as this one does beside
 * the sidebar's 0.5px divider: onto the panel's border and out of the panel.
 */
function enclosedViewBounds(edges: {
  bottom: number;
  left: number;
  right: number;
  top: number;
}): SurfaceBounds {
  const x = Math.max(0, Math.ceil(edges.left));
  const y = Math.max(0, Math.ceil(edges.top));
  return {
    height: Math.max(1, Math.floor(edges.bottom) - y),
    width: Math.max(1, Math.floor(edges.right) - x),
    x,
    y,
  };
}

/**
 * The slot's rounded corners (styles.css), whole pixels down so the page
 * stays inside the panel's curve; undefined while every corner is square.
 */
function viewCornerRadii(element: HTMLElement): BrowserSidebarCornerRadii | undefined {
  const style = getComputedStyle(element);
  const radii = {
    bottomLeft: wholePixelsDown(style.borderBottomLeftRadius),
    bottomRight: wholePixelsDown(style.borderBottomRightRadius),
    topLeft: wholePixelsDown(style.borderTopLeftRadius),
    topRight: wholePixelsDown(style.borderTopRightRadius),
  };
  return Object.values(radii).some((value) => value > 0) ? radii : undefined;
}

/** A computed length in whole pixels; 0 for anything not in pixels. */
function wholePixelsDown(value: string) {
  const pixels = Number.parseFloat(value);
  return value.endsWith("px") && pixels > 0 ? Math.floor(pixels) : 0;
}

function BrowserUnavailable({
  canOpenExternal,
  url,
}: {
  canOpenExternal: boolean;
  url: string;
}) {
  const messages = useCommaMessages();
  return (
    <div className="comma-chat-sidebar-browser-unavailable">
      <p>{messages.browser_embedded_unavailable()}</p>
      {needsDesktopApp() ? (
        <Button
          className="h-7 px-lg"
          hierarchy="secondary-gray"
          onPress={() => requestDesktopApp("browser")}
          size="medium"
        >
          {messages.desktop_app_get()}
        </Button>
      ) : null}
      {canOpenExternal ? (
        <a href={url} rel="noopener noreferrer" target="_blank">
          {messages.tasks_open_in_browser()}
        </a>
      ) : (
        <p className="break-all text-xs">{url}</p>
      )}
    </div>
  );
}

function normalizeBrowserAddress(value: string) {
  const candidate = value.trim();
  if (!candidate) return undefined;
  const withProtocol = /^[a-z][a-z\d+.-]*:/i.test(candidate)
    ? candidate
    : `https://${candidate}`;
  try {
    const url = new URL(withProtocol);
    return url.protocol === "http:" || url.protocol === "https:"
      ? url.toString()
      : undefined;
  } catch {
    return undefined;
  }
}

function BrowserPageIcon({ favicon }: { favicon: string | undefined }) {
  const [failed, setFailed] = useState<string>();
  if (!favicon || failed === favicon) return <GlobeIcon className="size-4" />;
  return (
    <img
      alt=""
      className="size-4 object-contain"
      draggable={false}
      onError={() => setFailed(favicon)}
      src={favicon}
    />
  );
}

function SidebarTaskIcon({ target }: { target: ChatSidebarConversationTarget }) {
  const task = useTaskSummary(target.groupId, target.conversationId);
  const loop = task?.loop;
  const bucket = taskStatusBucket(task?.status ?? "unknown", {
    loopState: loop?.state,
  });
  const loopStanding =
    loop?.state === "pending"
      ? ({ kind: "pending" } as const)
      : loop?.state === "active"
        ? ({
            kind: (() => {
              const trigger = taskLoopTriggerType(loop.cadence);
              return trigger === "unknown" ? "other" : trigger;
            })(),
          } as const)
        : undefined;
  return (
    <span
      className="comma-inline-task-icon"
      data-task-status={task?.status ?? "unknown"}
    >
      {taskStatusIcon(bucket, {
        spins: task !== undefined,
        // A Task whose Loop stopped or stands waiting between runs does not spin.
        loopStop:
          loop?.state === "paused"
            ? { failed: taskLoopStoppedOnError(loop) }
            : undefined,
        loopStanding,
      })}
    </span>
  );
}
