import type { ListedScreen } from "@comma/core-client";
import type { HomeWidgetRecord } from "../home/spaces/homeLayoutModel";
import { openMiniAppRunLink } from "../../miniAppRunLink";
import {
  getNativeBridge,
  maxBrowserSidebarSessionsPerOwner,
  type BrowserSidebarState,
} from "@comma/native-bridge";
import {
  createContext,
  useCallback,
  useContext,
  useEffect,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  type ReactNode,
  type RefObject,
} from "react";
import {
  commaChatSidebarDefaultWidth,
  commaChatSidebarMinWidth,
} from "../shellGeometry";
import {
  conversationFileSourceKey,
  type ConversationFileSource,
} from "../../runtime-files/fileSources";
import type { ChatParticipantStatus } from "@comma/core/chat";
import type { SessionBrowserBinding } from "@comma/core/contract";
import { filePreviewKind } from "../file-preview/FilePreviewContent";
import { focusScreenWindow } from "../remote-screen/screenWindows";
import type { AscViewName } from "@comma/core/contract";

export type ChatSidebarHost = {
  conversationId: string;
  groupId: string;
  workspaceId: string;
};

export type ChatSidebarConversationTarget = ChatSidebarHost & {
  kind: "agent_task";
  title?: string | undefined;
};

/** What a browser tab holds: a web page, or a coding sandbox's terminal, which has no address bar. */
export type ChatSidebarBrowserKind = "page" | "terminal";

export type ChatSidebarBrowserTarget = {
  kind?: ChatSidebarBrowserKind | undefined;
  /** A terminal's Task: the Task has one terminal tab, which opening it again brings to the front and reconnects. */
  taskId?: string | undefined;
  title?: string | undefined;
  url: string;
};

export type ChatSidebarBrowserPage = {
  closeBeforeOpenSessionIds?: string[] | undefined;
  favicon?: string | undefined;
  id: string;
  /** A terminal tab; a page where not given. */
  kind?: ChatSidebarBrowserKind | undefined;
  navigationRevision: number;
  /** The Task a terminal tab belongs to. */
  taskId?: string | undefined;
  title?: string | undefined;
  url: string;
};

/** A Drive file previewed as a tab; `id` is the Drive file id. */
export type ChatSidebarDrivePreview = {
  id: string;
  name: string;
};

export type ChatSidebarHistoryPage = {
  id: string;
  groupId: string;
  participant: Pick<
    ChatParticipantStatus,
    "actorRole" | "conversationId" | "participantId" | "name"
  >;
};

/** A coding Task's changes as a tab: its session branch's diff, from its sandbox or GitHub. One tab per Task. */
export type ChatSidebarChangesPage = {
  id: string;
  workspaceId: string;
  taskId: string;
  /** The session branch, for the tab's name. */
  branch?: string | undefined;
  /** The branch it starts from, and the repository, for the tab's links to GitHub. */
  base?: string | undefined;
  repo?: { owner: string; name: string } | undefined;
  /** The file the tab shows first; opening the tab again at another file changes it. */
  file?: string | undefined;
  /** The sandbox ran when the tab was opened, so a pull request can be made from it. */
  ready?: boolean | undefined;
  /** Counts the times the tab was opened: each one reads the changes again. */
  revision: number;
};

export type ChatSidebarFilePreview = {
  id: string;
  source: ConversationFileSource;
  /** The Agent whose new version of a document this is, sent while the reader was in its chat: the tab types it in. */
  writer?: string | undefined;
};

/**
 * A file preview's tab. A Markdown document has one tab in its conversation whichever message carries it: a later
 * version of it shows in the same tab.
 */
export const filePreviewTabId = (source: ConversationFileSource) =>
  filePreviewKind(source.fileName, source.mimeType) === "markdown"
    ? JSON.stringify([
        "document",
        source.groupId,
        source.conversationId,
        source.fileName,
      ])
    : conversationFileSourceKey(source);

/** A computer's screen, live, as a tab: the big screen of a computer-use session. */
export type ChatSidebarScreenPage = {
  id: string;
  workspaceId: string;
  device: string;
  /** The apps an app stream shows; empty for the frontmost app. */
  apps: string[];
  /**
   * What it shows first, when not an app's windows: a computer opened for itself shows its display; `models`, the
   * computer's simulators and emulators to start, where none runs.
   */
  target?: "display" | "models" | undefined;
  /** One of the computer's devices this page shows, instead of the computer's own screen. */
  screen?: ListedScreen | undefined;
  /**
   * The Task whose sandbox `device` is, for the screen of one: the page only looks (no Control, nothing else of the
   * device), and its view asks the sandbox to show the screen while it is open (`coding.screen`).
   */
  task?: string | undefined;
  /** The sidebar host conversation that opened this screen page (kept across pop-out windows and route switches). */
  host?: ChatSidebarHost | undefined;
};

/** A screen page's id: one tab per computer and set of apps. */
export function screenPageId(
  page: Pick<ChatSidebarScreenPage, "device" | "apps" | "screen" | "target">
) {
  return JSON.stringify([
    page.device,
    ...page.apps,
    ...(page.screen ? [page.screen.id, page.screen.instance] : []),
    ...(!page.screen && page.target === "models" ? ["models"] : []),
  ]);
}

/** A Mini App running beside the chat: one tab per app. */
export type ChatSidebarAppPage = {
  id: string;
  appId: string;
  workspaceId: string;
  name: string;
  /** The Version a Task's card previews; the app's live Version where not given. */
  version?: number | undefined;
  /** Present when opened from a collaborative Task: runs under the collaboration access scope. */
  collaboration?: { group: string; task: string } | undefined;
};

export type ChatSidebarStillfailPreview = {
  id: string;
  href: string;
  title?: string | undefined;
  workspaceId: string;
};

export type ChatSidebarMailPreview = {
  id: string;
  href: string;
  sourceId?: string | undefined;
  title?: string | undefined;
  workspaceId: string;
};

/**
 * An agent's cloud browser docked as a tab: one per browser (`id`, `agentBrowserId`). `conversationId` and
 * `participantId` name whose browser it is, so the tab can ask the core to read it again.
 */
export type ChatSidebarAgentBrowserPage = {
  id: string;
  workspaceId: string;
  binding: SessionBrowserBinding;
  conversationId: string;
  participantId?: string | undefined;
};

/** An App Store Connect overview (`view === undefined`) or view of a workspace as a tab. */
export type ChatSidebarAscPage = {
  id: string;
  workspaceId: string;
  view?: AscViewName | undefined;
};

/** An App Store Connect tab id: one tab per workspace and view (empty string for overview). */
export const ascPageId = (workspaceId: string, view?: AscViewName) =>
  JSON.stringify([workspaceId, view ?? ""]);

/** A Figma-grade whiteboard tab beside the chat: `id` is `boardId`. */
export type ChatSidebarWhiteboardPage = {
  id: string;
  boardId: string;
  title: string;
  groupId: string;
  conversationId: string;
  workspaceId: string;
};

/** A Home widget open at full size: one at a time, the next one takes its place. */
export type ChatSidebarWidgetPage = {
  /** Home's id for it: what was answered in it hangs on this. */
  id: string;
  workspaceId: string;
  /** The widget as it was opened: what shows once it is off Home. */
  widget: HomeWidgetRecord;
};

export type ChatSidebarSurface =
  | "agentBrowser"
  | "app"
  | "asc"
  | "browser"
  | "chat"
  | "drive"
  | "history"
  | "file"
  | "screen"
  | "changes"
  | "stillfail"
  | "mail"
  | "whiteboard"
  | "widget";

export type ChatSidebarSession = {
  activeBrowserPageId?: string | undefined;
  activeDrivePreviewId?: string | undefined;
  activeFilePreviewId?: string | undefined;
  filePreviews?: ChatSidebarFilePreview[];
  activeSurface: ChatSidebarSurface;
  browserPages: ChatSidebarBrowserPage[];
  chats: ChatSidebarConversationTarget[];
  activeChatId?: string | undefined;
  drivePreviews: ChatSidebarDrivePreview[];
  historyPages?: ChatSidebarHistoryPage[];
  activeHistoryPageId?: string | undefined;
  changesPages?: ChatSidebarChangesPage[];
  activeChangesPageId?: string | undefined;
  screenPages?: ChatSidebarScreenPage[];
  activeScreenPageId?: string | undefined;
  appPages?: ChatSidebarAppPage[];
  activeAppPageId?: string | undefined;
  stillfailPreviews?: ChatSidebarStillfailPreview[];
  activeStillfailPreviewId?: string | undefined;
  mailPreviews?: ChatSidebarMailPreview[];
  activeMailPreviewId?: string | undefined;
  agentBrowsers?: ChatSidebarAgentBrowserPage[];
  activeAgentBrowserId?: string | undefined;
  ascPages?: ChatSidebarAscPage[];
  activeAscPageId?: string | undefined;
  whiteboardPages?: ChatSidebarWhiteboardPage[];
  activeWhiteboardPageId?: string | undefined;
  widgetPage?: ChatSidebarWidgetPage | undefined;
  /** Tabs the reader pinned, by tab id, in the order they were pinned: they lead the strip. */
  pinnedTabIds?: string[] | undefined;
};

export type ChatSidebarContextValue = {
  activeHost?: ChatSidebarHost | undefined;
  activeSession?: ChatSidebarSession | undefined;
  /** The host the sidebar shows now, read when an action needs it. */
  getActiveHost: () => ChatSidebarHost | undefined;
  /** Reads the sidebar session for a specific host (used by popped-out screen windows to route return handoffs). */
  getSessionForHost?:
    | ((host: ChatSidebarHost) => ChatSidebarSession | undefined)
    | undefined;
  addBrowserTab: (host: ChatSidebarHost) => void;
  canOpenChildChat: (host: ChatSidebarHost) => boolean;
  closeBrowserPage: (host: ChatSidebarHost, pageId: string) => void;
  closeChat: (host: ChatSidebarHost, chatId?: string) => void;
  closeDrivePreview: (host: ChatSidebarHost, previewId: string) => void;
  closeHistoryPage: (host: ChatSidebarHost, pageId: string) => void;
  closeChangesPage: (host: ChatSidebarHost, pageId: string) => void;
  closeScreenPage: (host: ChatSidebarHost, pageId: string) => void;
  closeAppPage: (host: ChatSidebarHost, pageId: string) => void;
  closeStillfailPreview: (host: ChatSidebarHost, previewId: string) => void;
  closeMailPreview: (host: ChatSidebarHost, previewId: string) => void;
  /** Closes an agent browser's tab; the browser itself keeps running. */
  closeAgentBrowser: (host: ChatSidebarHost, id: string) => void;
  closeAscPage: (host: ChatSidebarHost, pageId: string) => void;
  openWhiteboard: (
    host: ChatSidebarHost,
    target: Omit<ChatSidebarWhiteboardPage, "id">
  ) => void;
  selectWhiteboard: (host: ChatSidebarHost, boardId: string) => void;
  closeWhiteboard: (host: ChatSidebarHost, boardId: string) => void;
  updateWhiteboardTitle: (
    host: ChatSidebarHost,
    boardId: string,
    title: string
  ) => void;
  openWidgetPage: (host: ChatSidebarHost, page: ChatSidebarWidgetPage) => void;
  selectWidgetPage: (host: ChatSidebarHost) => void;
  closeWidgetPage: (host: ChatSidebarHost) => void;
  /** Opens a web page's address again in a new tab right after it, and selects it. */
  duplicateBrowserPage: (host: ChatSidebarHost, pageId: string) => void;
  getNativeBrowserCapacityBlockedEpoch: (sessionId: string) => number | undefined;
  isOpen: boolean;
  nativeBrowserCapacityEpoch: number;
  nativeBrowserStates: ReadonlyMap<string, BrowserSidebarState>;
  openBrowser: (host: ChatSidebarHost, target: ChatSidebarBrowserTarget) => void;
  openChat: (host: ChatSidebarHost, target: ChatSidebarConversationTarget) => void;
  openDrivePreview: (host: ChatSidebarHost, preview: ChatSidebarDrivePreview) => void;
  /**
   * Opens a file's tab and shows it. With `revision`, the file is a document just sent in the chat: a tab that shows
   * an earlier version of it takes this one where it stands. With no such tab, an Agent's document (`writer`) opens a
   * new one in front, and the reader's own opens none.
   */
  openFilePreview: (
    host: ChatSidebarHost,
    source: ConversationFileSource,
    revision?: { writer?: string | undefined }
  ) => void;
  selectFilePreview: (host: ChatSidebarHost, id: string) => void;
  closeFilePreview: (host: ChatSidebarHost, id: string) => void;
  openSessionHistory: (
    host: ChatSidebarHost,
    target: Omit<ChatSidebarHistoryPage, "id">
  ) => void;
  /** Opens (or returns to) a coding Task's changes tab, at `file` when given. */
  openCodingChanges: (
    host: ChatSidebarHost,
    target: Omit<ChatSidebarChangesPage, "id" | "revision">
  ) => void;
  openScreen: (
    host: ChatSidebarHost,
    target: Omit<ChatSidebarScreenPage, "id">
  ) => void;
  /** Opens (or returns to) a Mini App's tab. */
  openApp: (host: ChatSidebarHost, target: Omit<ChatSidebarAppPage, "id">) => void;
  /** Opens (or focuses) a still.fail conversation preview tab. */
  openStillfailPreview: (
    host: ChatSidebarHost,
    preview: ChatSidebarStillfailPreview
  ) => void;
  /** Opens (or focuses) an Outlook/Gmail email preview tab. */
  openMailPreview: (host: ChatSidebarHost, preview: ChatSidebarMailPreview) => void;
  /** Docks an agent's browser as a tab (or shows its tab), and opens the sidebar. */
  openAgentBrowser: (host: ChatSidebarHost, page: ChatSidebarAgentBrowserPage) => void;
  /** Opens (or returns to) an App Store Connect overview or view tab. */
  openAscPage: (host: ChatSidebarHost, target: Omit<ChatSidebarAscPage, "id">) => void;
  /** Opens (or returns to) an App Store Connect overview or view tab in the active host, if any. */
  openAscInActiveHost: (target: Omit<ChatSidebarAscPage, "id">) => boolean;
  registerHost: (
    host: ChatSidebarHost,
    options?: { commaCenter?: boolean | undefined; owner?: object | undefined }
  ) => () => void;
  /**
   * Marks the current route as one whose host is still loading. A sidebar the
   * reader opens meanwhile opens on the global host and becomes the route's
   * own once `owner` registers its host (`registerHost`).
   */
  registerPendingHost: (owner: object) => () => void;
  recordNativeBrowserState: (
    state: BrowserSidebarState,
    capacityAttemptEpoch?: number | undefined
  ) => void;
  selectBrowserPage: (host: ChatSidebarHost, pageId: string) => void;
  selectChat: (host: ChatSidebarHost, chatId?: string) => void;
  selectDrivePreview: (host: ChatSidebarHost, previewId: string) => void;
  selectHistoryPage: (host: ChatSidebarHost, pageId: string) => void;
  selectChangesPage: (host: ChatSidebarHost, pageId: string) => void;
  selectScreenPage: (host: ChatSidebarHost, pageId: string) => void;
  selectAppPage: (host: ChatSidebarHost, pageId: string) => void;
  selectStillfailPreview: (host: ChatSidebarHost, previewId: string) => void;
  updateStillfailPreviewTitle: (
    host: ChatSidebarHost,
    previewId: string,
    title: string
  ) => void;
  selectMailPreview: (host: ChatSidebarHost, previewId: string) => void;
  selectAgentBrowser: (host: ChatSidebarHost, id: string) => void;
  selectAscPage: (host: ChatSidebarHost, pageId: string) => void;
  updateMailPreviewTitle: (
    host: ChatSidebarHost,
    previewId: string,
    title: string
  ) => void;
  setTabPinned: (host: ChatSidebarHost, tabId: string, pinned: boolean) => void;
  toggle: (host: ChatSidebarHost) => void;
  toggleActive: () => void;
  /** The sidebar aside; the surface that renders it attaches the element. */
  trailingRef: RefObject<HTMLElement | null>;
  updateBrowserPage: (
    host: ChatSidebarHost,
    pageId: string,
    patch: Partial<Pick<ChatSidebarBrowserPage, "title" | "url">>
  ) => void;
  updateBrowserPageMetadata: (
    host: ChatSidebarHost,
    pageId: string,
    patch: Partial<Pick<ChatSidebarBrowserPage, "title" | "url">>
  ) => void;
};

/**
 * What acts on the sidebar, without what it shows. Each action is the same
 * function for the provider's life, so a surface that only opens or registers
 * things in the sidebar renders for none of its changes: the host each route
 * registers, a tab's title, a browser view's state.
 */
export type ChatSidebarActions = Omit<
  ChatSidebarContextValue,
  | "activeHost"
  | "activeSession"
  | "canOpenChildChat"
  | "isOpen"
  | "nativeBrowserCapacityEpoch"
  | "nativeBrowserStates"
>;

// The sidebar width changes on every pointer move of a resize drag; it lives
// in its own context so only width consumers re-render while dragging.
type ChatSidebarWidthContextValue = {
  setWidth: (width: number) => void;
  width: number;
};

type ChatSidebarRegistry = {
  activeHost?: ChatSidebarHost | undefined;
  commaCenterLineage: ReadonlySet<string>;
  openSessionKeys: ReadonlySet<string>;
  sessions: ReadonlyMap<string, ChatSidebarSession>;
};

const maxRememberedCommaLineageChats = 96;
const ChatSidebarContext = createContext<ChatSidebarContextValue | null>(null);
const ChatSidebarActionsContext = createContext<ChatSidebarActions | null>(null);
// Whether the sidebar is open changes only when it opens or closes: layout that
// answers to it reads it alone.
const ChatSidebarOpenContext = createContext(false);
const ChatSidebarWidthContext = createContext<ChatSidebarWidthContextValue | null>(
  null
);

const emptySession = (): ChatSidebarSession => ({
  activeSurface: "browser",
  browserPages: [],
  chats: [],
  drivePreviews: [],
  historyPages: [],
  filePreviews: [],
  screenPages: [],
  changesPages: [],
  appPages: [],
  stillfailPreviews: [],
  mailPreviews: [],
  agentBrowsers: [],
  ascPages: [],
  whiteboardPages: [],
});

export function activeSidebarChat(session: ChatSidebarSession | undefined) {
  return (
    session?.chats.find((chat) => chatSidebarHostKey(chat) === session.activeChatId) ??
    session?.chats[0]
  );
}

const globalBrowserHost: ChatSidebarHost = {
  conversationId: "__global_browser__",
  groupId: "__global__",
  workspaceId: "__global__",
};

/**
 * Drive is not a conversation, so its previews hang off one shared host —
 * the same arrangement the global browser uses. The Drive route registers it
 * while mounted, which is what makes the shell's one right sidebar show Drive
 * file tabs instead of a second sidebar of its own.
 */
export const driveSidebarHost: ChatSidebarHost = {
  conversationId: "__global_drive__",
  groupId: "__global__",
  workspaceId: "__global__",
};

/** The Apps gallery's apps open beside it on one shared host, as Drive's previews do. */
export const appsSidebarHost: ChatSidebarHost = {
  conversationId: "__global_apps__",
  groupId: "__global__",
  workspaceId: "__global__",
};

/**
 * Plugins is not a conversation: App Store Connect tabs opened from Plugins hang off a per-workspace host so tabs
 * opened in one Workspace are not shared with another.
 */
export const pluginsSidebarHost = (workspaceId: string): ChatSidebarHost => ({
  conversationId: `__global_plugins__:${workspaceId}`,
  groupId: "__global__",
  workspaceId: "__global__",
});

/** Tasks is not a conversation, so Monoid pages opened from the board hang off one shared host. */
export const tasksSidebarHost: ChatSidebarHost = {
  conversationId: "__global_tasks__",
  groupId: "__global__",
  workspaceId: "__global__",
};

/**
 * People is not a conversation either: a person's Tasks open beside it on a host of its own, one per Workspace, so a
 * Task opened in one Workspace is not shown beside another's People.
 */
export const peopleSidebarHost = (workspaceId: string): ChatSidebarHost => ({
  conversationId: `__global_people__:${workspaceId}`,
  // The shared hosts' group: what tells a page's host from a conversation's elsewhere (screenToChat).
  groupId: "__global__",
  workspaceId: "__global__",
});

/** A host that is a page, not a conversation (Drive, Apps, Tasks, People, the global browser). */
export const isPageSidebarHost = (host: ChatSidebarHost) =>
  host.conversationId.startsWith("__global_");

// Every `BrowserSidebarState` field the renderer reads; `surface` is Main's
// window-registry geometry, carried for tooling and changing on every frame
// of a drag.
const samePasskeyPrompt = (
  previous: BrowserSidebarState["passkey"],
  next: BrowserSidebarState["passkey"]
) =>
  previous === next ||
  (previous !== undefined &&
    next !== undefined &&
    previous.site === next.site &&
    previous.kind === next.kind &&
    previous.phase === next.phase &&
    previous.qr === next.qr &&
    previous.bluetooth === next.bluetooth &&
    previous.securityKey === next.securityKey);

const sameConsumedBrowserState = (
  previous: BrowserSidebarState | undefined,
  next: BrowserSidebarState
) =>
  previous !== undefined &&
  samePasskeyPrompt(previous.passkey, next.passkey) &&
  previous.available === next.available &&
  previous.active === next.active &&
  previous.canGoBack === next.canGoBack &&
  previous.canGoForward === next.canGoForward &&
  previous.loading === next.loading &&
  previous.title === next.title &&
  previous.favicon === next.favicon &&
  previous.visible === next.visible &&
  previous.url === next.url &&
  previous.reason === next.reason &&
  previous.reasonCode === next.reasonCode &&
  previous.agentControl === next.agentControl &&
  previous.agentControlOverlayActive === next.agentControlOverlayActive &&
  previous.agentControlReturnRevision === next.agentControlReturnRevision &&
  previous.agentControlOverlayUnavailable === next.agentControlOverlayUnavailable;

export function ChatSidebarProvider({ children }: { children: ReactNode }) {
  const activeRegistration = useRef<symbol | undefined>(undefined);
  // The route whose host is still loading, and the route a sidebar opened on
  // the global host belongs to (see `registerPendingHost`).
  const pendingHostOwner = useRef<object | undefined>(undefined);
  const globalSidebarOwner = useRef<object | undefined>(undefined);
  const trailingRef = useRef<HTMLElement | null>(null);
  const [width, setWidthState] = useState(commaChatSidebarDefaultWidth);
  const [registry, setRegistry] = useState<ChatSidebarRegistry>({
    commaCenterLineage: new Set(),
    openSessionKeys: new Set(),
    sessions: new Map(),
  });
  const [nativeBrowserCapacityEpoch, setNativeBrowserCapacityEpoch] = useState(0);
  const nativeBrowserCapacityEpochRef = useRef(0);
  const [nativeBrowserStates, setNativeBrowserStates] = useState<
    ReadonlyMap<string, BrowserSidebarState>
  >(new Map());
  const nativeBrowserStatesRef = useRef<ReadonlyMap<string, BrowserSidebarState>>(
    new Map()
  );
  // The owner-targeted event stream outlives renderer retention. Keep its active
  // set separate so a forgotten session can still signal one capacity release.
  const activeNativeBrowserSessionIdsRef = useRef<ReadonlySet<string>>(new Set());
  const nativeBrowserCapacityBlockedEpochsRef = useRef<ReadonlyMap<string, number>>(
    new Map()
  );
  const registrySessionsRef = useRef(registry.sessions);
  const activeHostRef = useRef(registry.activeHost);
  const retainedNativeBrowserSessionsRef = useRef<ReadonlySet<string>>(new Set());
  const providerMountedRef = useRef(true);
  registrySessionsRef.current = registry.sessions;
  activeHostRef.current = registry.activeHost;
  const getActiveHost = useCallback(() => activeHostRef.current, []);
  const getSessionForHost = useCallback(
    (host: ChatSidebarHost) =>
      registrySessionsRef.current.get(chatSidebarHostKey(host)),
    []
  );

  const observeNativeBrowserState = useCallback((state: BrowserSidebarState) => {
    const sessionId = state.sessionId;
    if (!sessionId || state.reasonCode === "capacity") return;
    const wasActive = activeNativeBrowserSessionIdsRef.current.has(sessionId);
    const activeSessionIds = new Set(activeNativeBrowserSessionIdsRef.current);
    if (state.active) {
      activeSessionIds.add(sessionId);
    } else {
      activeSessionIds.delete(sessionId);
    }
    activeNativeBrowserSessionIdsRef.current = activeSessionIds;
    if (wasActive && !state.active) {
      nativeBrowserCapacityEpochRef.current += 1;
      setNativeBrowserCapacityEpoch(nativeBrowserCapacityEpochRef.current);
    }
  }, []);

  const persistNativeBrowserState = useCallback(
    (state: BrowserSidebarState, capacityAttemptEpoch?: number | undefined) => {
      const sessionId = state.sessionId;
      if (!sessionId) return;
      // A delayed capacity settlement belongs to an older open attempt. Once a
      // newer authoritative settlement has made this same session active, do
      // not let the old reply replace it with a blocked snapshot.
      if (
        state.reasonCode === "capacity" &&
        nativeBrowserStatesRef.current.get(sessionId)?.active
      ) {
        return;
      }
      // The bounds sync acks a state on every frame of a window or sidebar
      // drag, and Main broadcasts the same state again as a changed event.
      // Only `surface` moves in those — per-frame geometry with no renderer
      // consumer — so a state that changed nothing the renderer reads is not
      // republished; doing so re-rendered every sidebar consumer per frame.
      if (
        state.reasonCode === undefined &&
        sameConsumedBrowserState(nativeBrowserStatesRef.current.get(sessionId), state)
      ) {
        return;
      }
      const blockedEpochs = new Map(nativeBrowserCapacityBlockedEpochsRef.current);
      if (state.reasonCode === "capacity") {
        const observedEpoch =
          capacityAttemptEpoch ?? nativeBrowserCapacityEpochRef.current;
        const existingEpoch = blockedEpochs.get(sessionId);
        blockedEpochs.set(
          sessionId,
          capacityAttemptEpoch !== undefined || existingEpoch === undefined
            ? observedEpoch
            : Math.min(existingEpoch, observedEpoch)
        );
      } else {
        blockedEpochs.delete(sessionId);
      }
      nativeBrowserCapacityBlockedEpochsRef.current = blockedEpochs;
      const states = new Map(nativeBrowserStatesRef.current);
      states.set(sessionId, state);
      nativeBrowserStatesRef.current = states;
      setNativeBrowserStates(states);
      setRegistry((current) =>
        updateBrowserPageFromNativeState(current, sessionId, state)
      );
    },
    []
  );

  const recordNativeBrowserState = useCallback<
    ChatSidebarContextValue["recordNativeBrowserState"]
  >(
    (state, capacityAttemptEpoch) => {
      observeNativeBrowserState(state);
      persistNativeBrowserState(state, capacityAttemptEpoch);
    },
    [observeNativeBrowserState, persistNativeBrowserState]
  );

  const forgetNativeBrowserState = useCallback((sessionId: string) => {
    if (nativeBrowserStatesRef.current.has(sessionId)) {
      const states = new Map(nativeBrowserStatesRef.current);
      states.delete(sessionId);
      nativeBrowserStatesRef.current = states;
      setNativeBrowserStates(states);
    }
    if (nativeBrowserCapacityBlockedEpochsRef.current.has(sessionId)) {
      const blockedEpochs = new Map(nativeBrowserCapacityBlockedEpochsRef.current);
      blockedEpochs.delete(sessionId);
      nativeBrowserCapacityBlockedEpochsRef.current = blockedEpochs;
    }
  }, []);

  const getNativeBrowserCapacityBlockedEpoch = useCallback(
    (sessionId: string) => nativeBrowserCapacityBlockedEpochsRef.current.get(sessionId),
    []
  );

  useEffect(() => {
    providerMountedRef.current = true;
    return () => {
      providerMountedRef.current = false;
    };
  }, []);

  useEffect(() => {
    const bridge = getNativeBridge();
    if (bridge.platform !== "electron") return undefined;
    return bridge.browserSidebar.onChanged((state) => {
      observeNativeBrowserState(state);
      if (
        !state.sessionId ||
        !hasBrowserPageSession(registrySessionsRef.current, state.sessionId)
      ) {
        return;
      }
      persistNativeBrowserState(state);
    });
  }, [observeNativeBrowserState, persistNativeBrowserState]);

  useEffect(() => {
    const bridge = getNativeBridge();
    if (bridge.platform !== "electron") return undefined;
    return bridge.browserSidebar.onOpenTabRequested(({ tabId, url }) => {
      setRegistry((current) => openRequestedBrowserTab(current, tabId, url));
    });
  }, []);

  useEffect(() => {
    const bridge = getNativeBridge();
    if (bridge.platform !== "electron") return undefined;
    // Removing the page is enough: the retained-sessions effect below closes
    // its native session, which settles Main's pending close request.
    return bridge.browserSidebar.onCloseTabRequested(({ tabId }) => {
      setRegistry((current) => closeRequestedBrowserTab(current, tabId));
    });
  }, []);

  useEffect(() => {
    const retained = new Set<string>();
    for (const [hostKey, session] of registry.sessions) {
      for (const page of session.browserPages) {
        if (!page.url) continue;
        retained.add(chatSidebarBrowserPageSessionId(hostKey, page.id));
      }
    }
    const bridge = getNativeBridge();
    if (bridge.platform === "electron") {
      for (const sessionId of retainedNativeBrowserSessionsRef.current) {
        if (retained.has(sessionId)) continue;
        void bridge.browserSidebar
          .close({ sessionId })
          .then((state) => {
            if (!providerMountedRef.current) return;
            observeNativeBrowserState({
              ...state,
              sessionId: state.sessionId ?? sessionId,
            });
            forgetNativeBrowserState(sessionId);
          })
          .catch(async () => {
            if (!providerMountedRef.current) return;
            try {
              const state = await bridge.browserSidebar.update({
                sessionId,
                visible: false,
              });
              if (!providerMountedRef.current) return;
              if (!state.active) {
                observeNativeBrowserState({
                  ...state,
                  sessionId: state.sessionId ?? sessionId,
                });
              }
            } catch {
              // The owner event stream remains the fallback capacity signal.
            }
            if (providerMountedRef.current) forgetNativeBrowserState(sessionId);
          });
      }
    } else {
      for (const sessionId of retainedNativeBrowserSessionsRef.current) {
        if (!retained.has(sessionId)) forgetNativeBrowserState(sessionId);
      }
    }
    retainedNativeBrowserSessionsRef.current = retained;
  }, [forgetNativeBrowserState, observeNativeBrowserState, registry.sessions]);

  useEffect(
    () => () => {
      const bridge = getNativeBridge();
      if (bridge.platform !== "electron") return;
      for (const sessionId of retainedNativeBrowserSessionsRef.current) {
        void bridge.browserSidebar.close({ sessionId }).catch(() => undefined);
      }
      retainedNativeBrowserSessionsRef.current = new Set();
    },
    []
  );

  const registerHost = useCallback<ChatSidebarContextValue["registerHost"]>(
    (host, options) => {
      const registration = Symbol(chatSidebarHostKey(host));
      activeRegistration.current = registration;
      const adoptsGlobalSidebar =
        options?.owner !== undefined && options.owner === globalSidebarOwner.current;
      globalSidebarOwner.current = undefined;
      setRegistry((current) => {
        const commaCenterLineage = options?.commaCenter
          ? addLineage(current.commaCenterLineage, host)
          : current.commaCenterLineage;
        if (
          sameChatSidebarHost(current.activeHost, host) &&
          commaCenterLineage === current.commaCenterLineage
        ) {
          return current;
        }
        const next = { ...current, activeHost: host, commaCenterLineage };
        return adoptsGlobalSidebar ? adoptGlobalSidebar(next, host) : next;
      });

      return () => {
        if (activeRegistration.current !== registration) return;
        activeRegistration.current = undefined;
        setRegistry((current) =>
          sameChatSidebarHost(current.activeHost, host)
            ? { ...current, activeHost: undefined }
            : current
        );
      };
    },
    []
  );

  const registerPendingHost = useCallback<
    ChatSidebarContextValue["registerPendingHost"]
  >((owner) => {
    pendingHostOwner.current = owner;
    return () => {
      if (pendingHostOwner.current === owner) pendingHostOwner.current = undefined;
    };
  }, []);

  const openBrowser = useCallback<ChatSidebarContextValue["openBrowser"]>(
    (host, target) => {
      if (openMiniAppRunLink(target.url)) return;
      const url = safeBrowserUrl(target.url);
      if (!url) return;
      const pageId = createBrowserPageId();
      setRegistry((current) => {
        // A Task's terminal has one tab: it comes to the front and loads its address again (a sandbox that came
        // back may answer at a new one), so the dead page of a stopped sandbox reconnects.
        const terminal =
          target.kind === "terminal" && target.taskId
            ? current.sessions
                .get(chatSidebarHostKey(host))
                ?.browserPages.find(
                  (page) => page.kind === "terminal" && page.taskId === target.taskId
                )
            : undefined;
        if (terminal) {
          const sessions = updateSidebarSession(current.sessions, host, (session) => ({
            ...session,
            activeBrowserPageId: terminal.id,
            activeSurface: "browser",
            browserPages: session.browserPages.map((page) =>
              page.id === terminal.id
                ? { ...page, url, navigationRevision: page.navigationRevision + 1 }
                : page
            ),
          }));
          return {
            ...current,
            activeHost: current.activeHost ?? host,
            openSessionKeys: openSidebarSession(
              current.openSessionKeys,
              sessions,
              host
            ),
            sessions,
          };
        }
        const sessions = updateSidebarSession(
          current.sessions,
          host,
          (session) => {
            const page: ChatSidebarBrowserPage = {
              id: pageId,
              ...(target.kind ? { kind: target.kind } : {}),
              ...(target.taskId ? { taskId: target.taskId } : {}),
              navigationRevision: 1,
              title: target.title,
              url,
            };
            return {
              ...session,
              activeBrowserPageId: page.id,
              activeSurface: "browser",
              browserPages: [...session.browserPages, page],
            };
          },
          pageId
        );
        return {
          ...current,
          activeHost: current.activeHost ?? host,
          openSessionKeys: openSidebarSession(current.openSessionKeys, sessions, host),
          sessions,
        };
      });
    },
    []
  );

  const duplicateBrowserPage = useCallback<
    ChatSidebarContextValue["duplicateBrowserPage"]
  >((host, pageId) => {
    const copyId = createBrowserPageId();
    setRegistry((current) => {
      const source = current.sessions
        .get(chatSidebarHostKey(host))
        ?.browserPages.find((page) => page.id === pageId);
      // A terminal is its Task's one tab, and a blank tab has nothing to copy.
      if (!source?.url || source.kind === "terminal") return current;
      const sessions = updateSidebarSession(
        current.sessions,
        host,
        (session) => {
          const copy: ChatSidebarBrowserPage = {
            ...(source.favicon ? { favicon: source.favicon } : {}),
            id: copyId,
            navigationRevision: 1,
            title: source.title,
            url: source.url,
          };
          const browserPages = [...session.browserPages];
          browserPages.splice(
            browserPages.findIndex((page) => page.id === pageId) + 1,
            0,
            copy
          );
          return {
            ...session,
            activeBrowserPageId: copy.id,
            activeSurface: "browser",
            browserPages,
          };
        },
        copyId
      );
      return {
        ...current,
        openSessionKeys: openSidebarSession(current.openSessionKeys, sessions, host),
        sessions,
      };
    });
  }, []);

  const setTabPinned = useCallback<ChatSidebarContextValue["setTabPinned"]>(
    (host, tabId, pinned) => {
      setRegistry((current) => {
        const key = chatSidebarHostKey(host);
        const session = current.sessions.get(key);
        const pinnedTabIds = session?.pinnedTabIds ?? [];
        if (!session || pinnedTabIds.includes(tabId) === pinned) return current;
        const sessions = new Map(current.sessions);
        sessions.set(key, {
          ...session,
          pinnedTabIds: pinned
            ? [...pinnedTabIds, tabId]
            : pinnedTabIds.filter((id) => id !== tabId),
        });
        return { ...current, sessions };
      });
    },
    []
  );

  const addBrowserTab = useCallback<ChatSidebarContextValue["addBrowserTab"]>(
    (host) => {
      const page = createBlankBrowserPage();
      setRegistry((current) => {
        const sessions = updateSidebarSession(current.sessions, host, (session) => {
          return {
            ...session,
            activeBrowserPageId: page.id,
            activeSurface: "browser",
            browserPages: [...session.browserPages, page],
          };
        });
        return {
          ...current,
          activeHost: current.activeHost ?? host,
          openSessionKeys: openSidebarSession(current.openSessionKeys, sessions, host),
          sessions,
        };
      });
    },
    []
  );

  const openChat = useCallback<ChatSidebarContextValue["openChat"]>((host, target) => {
    setRegistry((current) => {
      const sessions = updateSidebarSession(current.sessions, host, (session) => ({
        ...session,
        activeSurface: "chat",
        activeChatId: chatSidebarHostKey(target),
        chats: session.chats.some(
          (chat) => chatSidebarHostKey(chat) === chatSidebarHostKey(target)
        )
          ? session.chats.map((chat) =>
              chatSidebarHostKey(chat) === chatSidebarHostKey(target) ? target : chat
            )
          : [...session.chats, target],
      }));
      return {
        ...current,
        activeHost: current.activeHost ?? host,
        commaCenterLineage: addLineage(
          addLineage(current.commaCenterLineage, host),
          target
        ),
        openSessionKeys: openSidebarSession(current.openSessionKeys, sessions, host),
        sessions,
      };
    });
  }, []);

  const toggle = useCallback<ChatSidebarContextValue["toggle"]>((host) => {
    setRegistry((current) => {
      const key = chatSidebarHostKey(host);
      if (!current.sessions.has(key)) return current;
      const openSessionKeys = new Set(current.openSessionKeys);
      if (openSessionKeys.has(key)) {
        openSessionKeys.delete(key);
      } else {
        openSessionKeys.add(key);
      }
      return { ...current, openSessionKeys };
    });
  }, []);

  const toggleActive = useCallback<ChatSidebarContextValue["toggleActive"]>(() => {
    const page = createBlankBrowserPage();
    // A route still loading its host has none yet: the sidebar opens on the
    // global host and stays open as the route's own once the host arrives.
    globalSidebarOwner.current = pendingHostOwner.current;
    setRegistry((current) => {
      const host = current.activeHost ?? globalBrowserHost;
      const key = chatSidebarHostKey(host);
      if (current.sessions.has(key)) {
        const openSessionKeys = new Set(current.openSessionKeys);
        if (openSessionKeys.has(key)) {
          openSessionKeys.delete(key);
        } else {
          openSessionKeys.add(key);
        }
        return { ...current, activeHost: host, openSessionKeys };
      }

      const sessions = updateSidebarSession(
        current.sessions,
        host,
        (session) => ({
          ...session,
          activeBrowserPageId: page.id,
          activeSurface: "browser",
          browserPages: [page],
        }),
        page.id
      );
      return {
        ...current,
        activeHost: host,
        openSessionKeys: openSidebarSession(current.openSessionKeys, sessions, host),
        sessions,
      };
    });
  }, []);

  const selectBrowserPage = useCallback<ChatSidebarContextValue["selectBrowserPage"]>(
    (host, pageId) => {
      setRegistry((current) => {
        const key = chatSidebarHostKey(host);
        const session = current.sessions.get(key);
        if (
          !session ||
          !session.browserPages.some((page) => page.id === pageId) ||
          (session.activeSurface === "browser" &&
            session.activeBrowserPageId === pageId)
        ) {
          return current;
        }
        const sessions = new Map(current.sessions);
        touchSidebarSession(sessions, key, {
          ...session,
          activeBrowserPageId: pageId,
          activeSurface: "browser",
        });
        return { ...current, sessions };
      });
    },
    []
  );

  const selectChat = useCallback<ChatSidebarContextValue["selectChat"]>(
    (host, chatId) => {
      setRegistry((current) => {
        const key = chatSidebarHostKey(host);
        const session = current.sessions.get(key);
        const activeChatId = chatId ?? session?.activeChatId;
        if (!session?.chats.some((chat) => chatSidebarHostKey(chat) === activeChatId))
          return current;
        if (session.activeSurface === "chat" && session.activeChatId === activeChatId)
          return current;
        const sessions = new Map(current.sessions);
        touchSidebarSession(sessions, key, {
          ...session,
          activeSurface: "chat",
          activeChatId,
        });
        return { ...current, sessions };
      });
    },
    []
  );

  const closeBrowserPage = useCallback<ChatSidebarContextValue["closeBrowserPage"]>(
    (host, pageId) => {
      setRegistry((current) =>
        closeBrowserPageInRegistry(current, chatSidebarHostKey(host), pageId)
      );
    },
    []
  );

  const closeChat = useCallback<ChatSidebarContextValue["closeChat"]>(
    (host, chatId) => {
      setRegistry((current) => {
        const key = chatSidebarHostKey(host);
        const session = current.sessions.get(key);
        if (!session) return current;
        const closingId = chatId ?? session.activeChatId;
        const index = session.chats.findIndex(
          (chat) => chatSidebarHostKey(chat) === closingId
        );
        if (index < 0) return current;
        const chats = session.chats.filter(
          (chat) => chatSidebarHostKey(chat) !== closingId
        );
        const next = chats[Math.min(index, chats.length - 1)];
        const sessions = new Map(current.sessions);
        touchSidebarSession(sessions, key, {
          ...session,
          chats,
          activeChatId:
            closingId === session.activeChatId
              ? next && chatSidebarHostKey(next)
              : session.activeChatId,
          activeSurface:
            session.activeSurface === "chat" && chats.length === 0
              ? session.browserPages.length
                ? "browser"
                : session.drivePreviews.length
                  ? "drive"
                  : session.historyPages?.length
                    ? "history"
                    : "file"
              : session.activeSurface,
        });
        return finishSidebarTabClose(current, sessions, host);
      });
    },
    []
  );

  const openFilePreview = useCallback<ChatSidebarContextValue["openFilePreview"]>(
    (host, source, revision) => {
      const id = filePreviewTabId(source);
      const preview: ChatSidebarFilePreview = {
        id,
        source,
        ...(revision?.writer ? { writer: revision.writer } : {}),
      };
      setRegistry((current) => {
        const shown = current.sessions
          .get(chatSidebarHostKey(host))
          ?.filePreviews?.some((item) => item.id === id);
        // A new version of a document already in a tab reaches that tab and moves nothing: the reader may be
        // reading another tab, or have the sidebar closed.
        if (revision && !shown && !revision.writer) return current;
        if (revision && shown)
          return {
            ...current,
            sessions: updateSidebarSession(current.sessions, host, (session) => ({
              ...session,
              filePreviews: (session.filePreviews ?? []).map((item) =>
                item.id === id ? preview : item
              ),
            })),
          };
        const sessions = updateSidebarSession(current.sessions, host, (session) => ({
          ...session,
          activeSurface: "file",
          activeFilePreviewId: id,
          filePreviews: shown
            ? (session.filePreviews ?? []).map((item) =>
                item.id === id ? preview : item
              )
            : [
                ...(session.filePreviews ?? []).slice(
                  -(maxBrowserSidebarSessionsPerOwner - 1)
                ),
                preview,
              ],
        }));
        return {
          ...current,
          activeHost: revision ? current.activeHost : (current.activeHost ?? host),
          sessions,
          openSessionKeys: openSidebarSession(current.openSessionKeys, sessions, host),
        };
      });
    },
    []
  );

  const selectFilePreview = useCallback<ChatSidebarContextValue["selectFilePreview"]>(
    (host, id) => {
      setRegistry((current) => ({
        ...current,
        sessions: updateSidebarSession(current.sessions, host, (session) =>
          session.filePreviews?.some((preview) => preview.id === id)
            ? { ...session, activeSurface: "file", activeFilePreviewId: id }
            : session
        ),
      }));
    },
    []
  );

  const closeFilePreview = useCallback<ChatSidebarContextValue["closeFilePreview"]>(
    (host, id) => {
      setRegistry((current) => {
        const sessions = updateSidebarSession(current.sessions, host, (session) => {
          const previews = session.filePreviews ?? [];
          const index = previews.findIndex((preview) => preview.id === id);
          if (index < 0) return session;
          const filePreviews = previews.filter((preview) => preview.id !== id);
          const next = filePreviews[Math.min(index, filePreviews.length - 1)];
          return {
            ...session,
            filePreviews,
            activeFilePreviewId:
              session.activeFilePreviewId === id
                ? next?.id
                : session.activeFilePreviewId,
            activeSurface:
              session.activeSurface === "file" && !filePreviews.length
                ? session.chats.length
                  ? "chat"
                  : session.drivePreviews.length
                    ? "drive"
                    : session.historyPages?.length
                      ? "history"
                      : "browser"
                : session.activeSurface,
          };
        });
        return finishSidebarTabClose(current, sessions, host);
      });
    },
    []
  );

  const openDrivePreview = useCallback<ChatSidebarContextValue["openDrivePreview"]>(
    (host, preview) => {
      setRegistry((current) => {
        const sessions = updateSidebarSession(current.sessions, host, (session) => {
          const known = session.drivePreviews.some((entry) => entry.id === preview.id);
          return {
            ...session,
            activeDrivePreviewId: preview.id,
            activeSurface: "drive",
            // Re-opening a file focuses the tab it already has; a renamed file
            // refreshes its label rather than growing a second tab.
            drivePreviews: known
              ? session.drivePreviews.map((entry) =>
                  entry.id === preview.id ? preview : entry
                )
              : [...session.drivePreviews, preview],
          };
        });
        return {
          ...current,
          activeHost: current.activeHost ?? host,
          openSessionKeys: openSidebarSession(current.openSessionKeys, sessions, host),
          sessions,
        };
      });
    },
    []
  );

  const selectDrivePreview = useCallback<ChatSidebarContextValue["selectDrivePreview"]>(
    (host, previewId) => {
      setRegistry((current) => {
        const key = chatSidebarHostKey(host);
        const session = current.sessions.get(key);
        if (
          !session ||
          !session.drivePreviews.some((preview) => preview.id === previewId) ||
          (session.activeSurface === "drive" &&
            session.activeDrivePreviewId === previewId)
        ) {
          return current;
        }
        const sessions = new Map(current.sessions);
        touchSidebarSession(sessions, key, {
          ...session,
          activeDrivePreviewId: previewId,
          activeSurface: "drive",
        });
        return { ...current, sessions };
      });
    },
    []
  );

  const closeDrivePreview = useCallback<ChatSidebarContextValue["closeDrivePreview"]>(
    (host, previewId) => {
      setRegistry((current) => {
        const key = chatSidebarHostKey(host);
        const session = current.sessions.get(key);
        if (!session) return current;
        const index = session.drivePreviews.findIndex(
          (preview) => preview.id === previewId
        );
        if (index === -1) return current;

        const drivePreviews = session.drivePreviews.filter(
          (preview) => preview.id !== previewId
        );
        const sessions = new Map(current.sessions);
        sessions.delete(key);

        if (
          drivePreviews.length === 0 &&
          session.browserPages.length === 0 &&
          !session.chats.length &&
          !session.historyPages?.length &&
          !session.filePreviews?.length &&
          !session.screenPages?.length &&
          !session.changesPages?.length &&
          !session.appPages?.length &&
          !session.stillfailPreviews?.length &&
          !session.mailPreviews?.length &&
          !session.agentBrowsers?.length &&
          !session.ascPages?.length &&
          !session.whiteboardPages?.length &&
          !session.widgetPage
        ) {
          touchSidebarSession(sessions, key, emptySession());
          return finishSidebarTabClose(current, sessions, host);
        }

        const closingActive =
          session.activeSurface === "drive" &&
          session.activeDrivePreviewId === previewId;
        let activeDrivePreviewId = session.activeDrivePreviewId;
        let activeSurface = session.activeSurface;

        if (drivePreviews.length === 0) {
          activeDrivePreviewId = undefined;
          if (closingActive)
            activeSurface = session.chats.length
              ? "chat"
              : session.browserPages.length
                ? "browser"
                : "history";
        } else if (closingActive) {
          // Closing the active tab lands on its neighbour, the way the browser
          // tabs behave, so the panel never blanks between two open files.
          const next =
            drivePreviews[Math.min(index, drivePreviews.length - 1)] ??
            drivePreviews[0];
          activeDrivePreviewId = next?.id;
          activeSurface = "drive";
        } else if (
          activeDrivePreviewId &&
          !drivePreviews.some((preview) => preview.id === activeDrivePreviewId)
        ) {
          activeDrivePreviewId = drivePreviews[0]?.id;
        }

        touchSidebarSession(sessions, key, {
          ...session,
          activeDrivePreviewId,
          activeSurface,
          drivePreviews,
        });
        return finishSidebarTabClose(current, sessions, host);
      });
    },
    []
  );

  const openSessionHistory = useCallback<ChatSidebarContextValue["openSessionHistory"]>(
    (host, target) => {
      const id = JSON.stringify([
        target.groupId,
        target.participant.conversationId,
        target.participant.participantId,
      ]);
      setRegistry((current) => {
        const sessions = updateSidebarSession(current.sessions, host, (session) => {
          const pages = session.historyPages ?? [];
          const page = { ...target, id };
          return {
            ...session,
            activeSurface: "history",
            activeHistoryPageId: id,
            // Keep navigation metadata bounded; reopening focuses the same tab.
            historyPages: pages.some((item) => item.id === id)
              ? pages.map((item) => (item.id === id ? page : item))
              : [...pages.slice(-23), page],
          };
        });
        return {
          ...current,
          activeHost: current.activeHost ?? host,
          sessions,
          openSessionKeys: openSidebarSession(current.openSessionKeys, sessions, host),
        };
      });
    },
    []
  );

  const openScreen = useCallback<ChatSidebarContextValue["openScreen"]>(
    (host, target) => {
      const id = screenPageId(target);
      // A screen in a window of its own shows there: that window comes forward, and the panel stays as it is.
      if (focusScreenWindow(id)) return;
      setRegistry((current) => {
        const sessions = updateSidebarSession(current.sessions, host, (session) => {
          const pages = session.screenPages ?? [];
          const page = { ...target, id, host: target.host ?? host };
          return {
            ...session,
            activeSurface: "screen",
            activeScreenPageId: id,
            // A Connector runs at most four streams; reopening focuses the same tab.
            screenPages: pages.some((item) => item.id === id)
              ? pages.map((item) => (item.id === id ? page : item))
              : [...pages.slice(-3), page],
          };
        });
        return {
          ...current,
          activeHost: current.activeHost ?? host,
          sessions,
          openSessionKeys: openSidebarSession(current.openSessionKeys, sessions, host),
        };
      });
    },
    []
  );

  const openApp = useCallback<ChatSidebarContextValue["openApp"]>((host, target) => {
    const id = target.appId;
    setRegistry((current) => {
      const sessions = updateSidebarSession(current.sessions, host, (session) => {
        const pages = session.appPages ?? [];
        const page = { ...target, id };
        return {
          ...session,
          activeSurface: "app",
          activeAppPageId: id,
          // At most three apps run at once: reopening an app focuses its tab.
          appPages: pages.some((item) => item.id === id)
            ? pages.map((item) => (item.id === id ? page : item))
            : [...pages.slice(-2), page],
        };
      });
      return {
        ...current,
        activeHost: current.activeHost ?? host,
        sessions,
        openSessionKeys: openSidebarSession(current.openSessionKeys, sessions, host),
      };
    });
  }, []);

  const selectAppPage = useCallback<ChatSidebarContextValue["selectAppPage"]>(
    (host, pageId) => {
      setRegistry((current) => {
        const key = chatSidebarHostKey(host);
        const session = current.sessions.get(key);
        if (!session?.appPages?.some((page) => page.id === pageId)) return current;
        const sessions = new Map(current.sessions);
        touchSidebarSession(sessions, key, {
          ...session,
          activeSurface: "app",
          activeAppPageId: pageId,
        });
        return { ...current, sessions };
      });
    },
    []
  );

  const closeAppPage = useCallback<ChatSidebarContextValue["closeAppPage"]>(
    (host, pageId) => {
      setRegistry((current) => {
        const key = chatSidebarHostKey(host);
        const session = current.sessions.get(key);
        const index = session?.appPages?.findIndex((page) => page.id === pageId) ?? -1;
        if (!session || index < 0) return current;
        const appPages = session.appPages!.filter((page) => page.id !== pageId);
        const sessions = new Map(current.sessions);
        touchSidebarSession(sessions, key, {
          ...session,
          appPages,
          activeAppPageId:
            session.activeAppPageId === pageId
              ? appPages[Math.min(index, appPages.length - 1)]?.id
              : session.activeAppPageId,
        });
        return finishSidebarTabClose(current, sessions, host);
      });
    },
    []
  );

  const selectScreenPage = useCallback<ChatSidebarContextValue["selectScreenPage"]>(
    (host, pageId) => {
      setRegistry((current) => {
        const key = chatSidebarHostKey(host);
        const session = current.sessions.get(key);
        if (!session?.screenPages?.some((page) => page.id === pageId)) return current;
        const sessions = new Map(current.sessions);
        touchSidebarSession(sessions, key, {
          ...session,
          activeSurface: "screen",
          activeScreenPageId: pageId,
        });
        return { ...current, sessions };
      });
    },
    []
  );

  const closeScreenPage = useCallback<ChatSidebarContextValue["closeScreenPage"]>(
    (host, pageId) => {
      setRegistry((current) => {
        const key = chatSidebarHostKey(host);
        const session = current.sessions.get(key);
        const index =
          session?.screenPages?.findIndex((page) => page.id === pageId) ?? -1;
        if (!session || index < 0) return current;
        const screenPages = session.screenPages!.filter((page) => page.id !== pageId);
        const sessions = new Map(current.sessions);
        // With no screen left, the panel shows whatever the session still holds.
        touchSidebarSession(sessions, key, {
          ...session,
          screenPages,
          activeScreenPageId:
            session.activeScreenPageId === pageId
              ? screenPages[Math.min(index, screenPages.length - 1)]?.id
              : session.activeScreenPageId,
        });
        return finishSidebarTabClose(current, sessions, host);
      });
    },
    []
  );

  const openCodingChanges = useCallback<ChatSidebarContextValue["openCodingChanges"]>(
    (host, target) => {
      const id = JSON.stringify([target.workspaceId, target.taskId]);
      setRegistry((current) => {
        const sessions = updateSidebarSession(current.sessions, host, (session) => {
          const pages = session.changesPages ?? [];
          const shown = pages.find((item) => item.id === id);
          // Opening the tab again reads the changes again and lands on the file pressed.
          const page = { ...target, id, revision: (shown?.revision ?? -1) + 1 };
          return {
            ...session,
            activeSurface: "changes",
            activeChangesPageId: id,
            changesPages: shown
              ? pages.map((item) => (item.id === id ? page : item))
              : [...pages.slice(-23), page],
          };
        });
        return {
          ...current,
          activeHost: current.activeHost ?? host,
          sessions,
          openSessionKeys: openSidebarSession(current.openSessionKeys, sessions, host),
        };
      });
    },
    []
  );

  const selectChangesPage = useCallback<ChatSidebarContextValue["selectChangesPage"]>(
    (host, pageId) => {
      setRegistry((current) => {
        const key = chatSidebarHostKey(host);
        const session = current.sessions.get(key);
        if (!session?.changesPages?.some((page) => page.id === pageId)) return current;
        const sessions = new Map(current.sessions);
        touchSidebarSession(sessions, key, {
          ...session,
          activeSurface: "changes",
          activeChangesPageId: pageId,
        });
        return { ...current, sessions };
      });
    },
    []
  );

  const closeChangesPage = useCallback<ChatSidebarContextValue["closeChangesPage"]>(
    (host, pageId) => {
      setRegistry((current) => {
        const key = chatSidebarHostKey(host);
        const session = current.sessions.get(key);
        const index =
          session?.changesPages?.findIndex((page) => page.id === pageId) ?? -1;
        if (!session || index < 0) return current;
        const changesPages = session.changesPages!.filter((page) => page.id !== pageId);
        const closingActive =
          session.activeSurface === "changes" && session.activeChangesPageId === pageId;
        const sessions = new Map(current.sessions);
        const activeChangesPageId =
          session.activeChangesPageId === pageId
            ? changesPages[Math.min(index, changesPages.length - 1)]?.id
            : session.activeChangesPageId;
        const activeSurface =
          closingActive && !changesPages.length
            ? session.chats.length
              ? "chat"
              : session.browserPages.length
                ? "browser"
                : session.historyPages?.length
                  ? "history"
                  : "drive"
            : session.activeSurface;
        touchSidebarSession(sessions, key, {
          ...session,
          changesPages,
          activeChangesPageId,
          activeSurface,
        });
        return finishSidebarTabClose(current, sessions, host);
      });
    },
    []
  );

  const openStillfailPreview = useCallback<
    ChatSidebarContextValue["openStillfailPreview"]
  >((host, preview) => {
    setRegistry((current) => {
      const sessions = updateSidebarSession(current.sessions, host, (session) => {
        const existing = session.stillfailPreviews ?? [];
        const shown = existing.find((item) => item.id === preview.id);
        const merged = shown
          ? {
              ...shown,
              ...preview,
              title: preview.title ?? shown.title,
            }
          : preview;
        return {
          ...session,
          activeSurface: "stillfail",
          activeStillfailPreviewId: preview.id,
          stillfailPreviews: shown
            ? existing.map((item) => (item.id === preview.id ? merged : item))
            : [...existing.slice(-23), merged],
        };
      });
      return {
        ...current,
        activeHost: current.activeHost ?? host,
        sessions,
        openSessionKeys: openSidebarSession(current.openSessionKeys, sessions, host),
      };
    });
  }, []);

  const selectStillfailPreview = useCallback<
    ChatSidebarContextValue["selectStillfailPreview"]
  >((host, previewId) => {
    setRegistry((current) => {
      const key = chatSidebarHostKey(host);
      const session = current.sessions.get(key);
      if (!session?.stillfailPreviews?.some((item) => item.id === previewId)) {
        return current;
      }
      const sessions = new Map(current.sessions);
      touchSidebarSession(sessions, key, {
        ...session,
        activeSurface: "stillfail",
        activeStillfailPreviewId: previewId,
      });
      return { ...current, sessions };
    });
  }, []);

  const updateStillfailPreviewTitle = useCallback<
    ChatSidebarContextValue["updateStillfailPreviewTitle"]
  >((host, previewId, title) => {
    setRegistry((current) => {
      const key = chatSidebarHostKey(host);
      const session = current.sessions.get(key);
      const existing = session?.stillfailPreviews;
      if (!session || !existing) return current;
      const target = existing.find((item) => item.id === previewId);
      if (!target || target.title === title) return current;
      const sessions = new Map(current.sessions);
      touchSidebarSession(sessions, key, {
        ...session,
        stillfailPreviews: existing.map((item) =>
          item.id === previewId ? { ...item, title } : item
        ),
      });
      return { ...current, sessions };
    });
  }, []);

  const closeStillfailPreview = useCallback<
    ChatSidebarContextValue["closeStillfailPreview"]
  >((host, previewId) => {
    setRegistry((current) => {
      const key = chatSidebarHostKey(host);
      const session = current.sessions.get(key);
      const index =
        session?.stillfailPreviews?.findIndex((item) => item.id === previewId) ?? -1;
      if (!session || index < 0) return current;
      const stillfailPreviews = session.stillfailPreviews!.filter(
        (item) => item.id !== previewId
      );
      const closingActive =
        session.activeSurface === "stillfail" &&
        session.activeStillfailPreviewId === previewId;
      const sessions = new Map(current.sessions);
      const activeStillfailPreviewId =
        session.activeStillfailPreviewId === previewId
          ? stillfailPreviews[Math.min(index, stillfailPreviews.length - 1)]?.id
          : session.activeStillfailPreviewId;
      const activeSurface =
        closingActive && !stillfailPreviews.length
          ? session.chats.length
            ? "chat"
            : session.browserPages.length
              ? "browser"
              : session.drivePreviews.length
                ? "drive"
                : session.changesPages?.length
                  ? "changes"
                  : "history"
          : session.activeSurface;
      touchSidebarSession(sessions, key, {
        ...session,
        stillfailPreviews,
        activeStillfailPreviewId,
        activeSurface,
      });
      return finishSidebarTabClose(current, sessions, host);
    });
  }, []);

  const openMailPreview = useCallback<ChatSidebarContextValue["openMailPreview"]>(
    (host, preview) => {
      setRegistry((current) => {
        const sessions = updateSidebarSession(current.sessions, host, (session) => {
          const existing = session.mailPreviews ?? [];
          const shown = existing.find((item) => item.id === preview.id);
          const nextTitle =
            preview.title ??
            (shown && shown.sourceId === preview.sourceId ? shown.title : undefined);
          const merged: ChatSidebarMailPreview = {
            id: preview.id,
            href: preview.href,
            workspaceId: preview.workspaceId,
            ...(preview.sourceId ? { sourceId: preview.sourceId } : {}),
            ...(nextTitle ? { title: nextTitle } : {}),
          };
          return {
            ...session,
            activeSurface: "mail",
            activeMailPreviewId: preview.id,
            mailPreviews: shown
              ? existing.map((item) => (item.id === preview.id ? merged : item))
              : [...existing.slice(-23), merged],
          };
        });
        return {
          ...current,
          activeHost: current.activeHost ?? host,
          sessions,
          openSessionKeys: openSidebarSession(current.openSessionKeys, sessions, host),
        };
      });
    },
    []
  );

  const selectMailPreview = useCallback<ChatSidebarContextValue["selectMailPreview"]>(
    (host, previewId) => {
      setRegistry((current) => {
        const key = chatSidebarHostKey(host);
        const session = current.sessions.get(key);
        if (!session?.mailPreviews?.some((item) => item.id === previewId)) {
          return current;
        }
        const sessions = new Map(current.sessions);
        touchSidebarSession(sessions, key, {
          ...session,
          activeSurface: "mail",
          activeMailPreviewId: previewId,
        });
        return { ...current, sessions };
      });
    },
    []
  );

  const updateMailPreviewTitle = useCallback<
    ChatSidebarContextValue["updateMailPreviewTitle"]
  >((host, previewId, title) => {
    setRegistry((current) => {
      const key = chatSidebarHostKey(host);
      const session = current.sessions.get(key);
      const existing = session?.mailPreviews;
      if (!session || !existing) return current;
      const target = existing.find((item) => item.id === previewId);
      if (!target || target.title === title) return current;
      const sessions = new Map(current.sessions);
      touchSidebarSession(sessions, key, {
        ...session,
        mailPreviews: existing.map((item) =>
          item.id === previewId ? { ...item, title } : item
        ),
      });
      return { ...current, sessions };
    });
  }, []);

  const closeMailPreview = useCallback<ChatSidebarContextValue["closeMailPreview"]>(
    (host, previewId) => {
      setRegistry((current) => {
        const key = chatSidebarHostKey(host);
        const session = current.sessions.get(key);
        const index =
          session?.mailPreviews?.findIndex((item) => item.id === previewId) ?? -1;
        if (!session || index < 0) return current;
        const mailPreviews = session.mailPreviews!.filter(
          (item) => item.id !== previewId
        );
        const closingActive =
          session.activeSurface === "mail" && session.activeMailPreviewId === previewId;
        const sessions = new Map(current.sessions);
        const activeMailPreviewId =
          session.activeMailPreviewId === previewId
            ? mailPreviews[Math.min(index, mailPreviews.length - 1)]?.id
            : session.activeMailPreviewId;
        const activeSurface =
          closingActive && !mailPreviews.length
            ? session.chats.length
              ? "chat"
              : session.stillfailPreviews?.length
                ? "stillfail"
                : session.browserPages.length
                  ? "browser"
                  : session.drivePreviews.length
                    ? "drive"
                    : "history"
            : session.activeSurface;
        touchSidebarSession(sessions, key, {
          ...session,
          mailPreviews,
          activeMailPreviewId,
          activeSurface,
        });
        return finishSidebarTabClose(current, sessions, host);
      });
    },
    []
  );

  const openAgentBrowser = useCallback<ChatSidebarContextValue["openAgentBrowser"]>(
    (host, page) => {
      setRegistry((current) => {
        const sessions = updateSidebarSession(current.sessions, host, (session) => {
          const existing = session.agentBrowsers ?? [];
          return {
            ...session,
            activeSurface: "agentBrowser",
            activeAgentBrowserId: page.id,
            agentBrowsers: existing.some((item) => item.id === page.id)
              ? existing.map((item) => (item.id === page.id ? page : item))
              : [...existing, page],
          };
        });
        return {
          ...current,
          activeHost: current.activeHost ?? host,
          sessions,
          openSessionKeys: openSidebarSession(current.openSessionKeys, sessions, host),
        };
      });
    },
    []
  );

  const selectAgentBrowser = useCallback<ChatSidebarContextValue["selectAgentBrowser"]>(
    (host, id) => {
      setRegistry((current) => {
        const key = chatSidebarHostKey(host);
        const session = current.sessions.get(key);
        if (!session?.agentBrowsers?.some((item) => item.id === id)) return current;
        const sessions = new Map(current.sessions);
        touchSidebarSession(sessions, key, {
          ...session,
          activeSurface: "agentBrowser",
          activeAgentBrowserId: id,
        });
        return { ...current, sessions };
      });
    },
    []
  );

  const closeAgentBrowser = useCallback<ChatSidebarContextValue["closeAgentBrowser"]>(
    (host, id) => {
      setRegistry((current) => {
        const key = chatSidebarHostKey(host);
        const session = current.sessions.get(key);
        const index = session?.agentBrowsers?.findIndex((item) => item.id === id) ?? -1;
        if (!session || index < 0) return current;
        const agentBrowsers = session.agentBrowsers!.filter((item) => item.id !== id);
        const closingActive =
          session.activeSurface === "agentBrowser" &&
          session.activeAgentBrowserId === id;
        const sessions = new Map(current.sessions);
        touchSidebarSession(sessions, key, {
          ...session,
          agentBrowsers,
          activeAgentBrowserId:
            session.activeAgentBrowserId === id
              ? agentBrowsers[Math.min(index, agentBrowsers.length - 1)]?.id
              : session.activeAgentBrowserId,
          // The sidebar falls through to what else it holds; with nothing left, finishing the close shuts it.
          activeSurface:
            closingActive && !agentBrowsers.length ? "chat" : session.activeSurface,
        });
        return finishSidebarTabClose(current, sessions, host);
      });
    },
    []
  );

  const openAscPage = useCallback<ChatSidebarContextValue["openAscPage"]>(
    (host, target) => {
      setRegistry((current) => {
        const id = ascPageId(target.workspaceId, target.view);
        const sessions = updateSidebarSession(current.sessions, host, (session) => {
          const existing = session.ascPages ?? [];
          const shown = existing.some((page) => page.id === id);
          return {
            ...session,
            activeSurface: "asc",
            activeAscPageId: id,
            ascPages: shown ? existing : [...existing, { ...target, id }],
          };
        });
        return {
          ...current,
          activeHost: current.activeHost ?? host,
          sessions,
          openSessionKeys: openSidebarSession(current.openSessionKeys, sessions, host),
        };
      });
    },
    []
  );

  const openAscInActiveHost = useCallback<
    ChatSidebarContextValue["openAscInActiveHost"]
  >(
    (target) => {
      const host = getActiveHost();
      if (!host) return false;
      openAscPage(host, target);
      return true;
    },
    [getActiveHost, openAscPage]
  );

  const selectAscPage = useCallback<ChatSidebarContextValue["selectAscPage"]>(
    (host, pageId) => {
      setRegistry((current) => {
        const key = chatSidebarHostKey(host);
        const session = current.sessions.get(key);
        if (!session?.ascPages?.some((page) => page.id === pageId)) return current;
        const sessions = new Map(current.sessions);
        touchSidebarSession(sessions, key, {
          ...session,
          activeSurface: "asc",
          activeAscPageId: pageId,
        });
        return { ...current, sessions };
      });
    },
    []
  );

  const closeAscPage = useCallback<ChatSidebarContextValue["closeAscPage"]>(
    (host, pageId) => {
      setRegistry((current) => {
        const key = chatSidebarHostKey(host);
        const session = current.sessions.get(key);
        const index = session?.ascPages?.findIndex((page) => page.id === pageId) ?? -1;
        if (!session || index < 0) return current;
        const ascPages = session.ascPages!.filter((page) => page.id !== pageId);
        const activeAscPageId =
          session.activeAscPageId === pageId
            ? ascPages[Math.min(index, ascPages.length - 1)]?.id
            : session.activeAscPageId;
        const sessions = new Map(current.sessions);
        // With no view left, the sidebar shows what else it holds (`ChatSidebar` picks the surface).
        touchSidebarSession(sessions, key, { ...session, ascPages, activeAscPageId });
        return finishSidebarTabClose(current, sessions, host);
      });
    },
    []
  );

  const openWhiteboard = useCallback<ChatSidebarContextValue["openWhiteboard"]>(
    (host, target) => {
      setRegistry((current) => {
        const id = target.boardId;
        const sessions = updateSidebarSession(current.sessions, host, (session) => {
          const existing = session.whiteboardPages ?? [];
          const shown = existing.some((page) => page.id === id);
          return {
            ...session,
            activeSurface: "whiteboard",
            activeWhiteboardPageId: id,
            whiteboardPages: shown
              ? existing.map((page) =>
                  page.id === id ? { ...page, title: target.title || page.title } : page
                )
              : [...existing, { ...target, id }],
          };
        });
        return {
          ...current,
          activeHost: current.activeHost ?? host,
          sessions,
          openSessionKeys: openSidebarSession(current.openSessionKeys, sessions, host),
        };
      });
    },
    []
  );

  const selectWhiteboard = useCallback<ChatSidebarContextValue["selectWhiteboard"]>(
    (host, boardId) => {
      setRegistry((current) => {
        const key = chatSidebarHostKey(host);
        const session = current.sessions.get(key);
        if (!session?.whiteboardPages?.some((page) => page.id === boardId)) {
          return current;
        }
        const sessions = new Map(current.sessions);
        touchSidebarSession(sessions, key, {
          ...session,
          activeSurface: "whiteboard",
          activeWhiteboardPageId: boardId,
        });
        return { ...current, sessions };
      });
    },
    []
  );

  const closeWhiteboard = useCallback<ChatSidebarContextValue["closeWhiteboard"]>(
    (host, boardId) => {
      setRegistry((current) => {
        const key = chatSidebarHostKey(host);
        const session = current.sessions.get(key);
        const index =
          session?.whiteboardPages?.findIndex((page) => page.id === boardId) ?? -1;
        if (!session || index < 0) return current;
        const whiteboardPages = session.whiteboardPages!.filter(
          (page) => page.id !== boardId
        );
        const activeWhiteboardPageId =
          session.activeWhiteboardPageId === boardId
            ? whiteboardPages[Math.min(index, whiteboardPages.length - 1)]?.id
            : session.activeWhiteboardPageId;
        const sessions = new Map(current.sessions);
        touchSidebarSession(sessions, key, {
          ...session,
          whiteboardPages,
          activeWhiteboardPageId,
        });
        return finishSidebarTabClose(current, sessions, host);
      });
    },
    []
  );

  const updateWhiteboardTitle = useCallback<
    ChatSidebarContextValue["updateWhiteboardTitle"]
  >((host, boardId, title) => {
    setRegistry((current) => {
      const key = chatSidebarHostKey(host);
      const session = current.sessions.get(key);
      if (!session?.whiteboardPages?.some((page) => page.id === boardId)) {
        return current;
      }
      const sessions = new Map(current.sessions);
      touchSidebarSession(sessions, key, {
        ...session,
        whiteboardPages: session.whiteboardPages.map((page) =>
          page.id === boardId ? { ...page, title } : page
        ),
      });
      return { ...current, sessions };
    });
  }, []);

  const openWidgetPage = useCallback<ChatSidebarContextValue["openWidgetPage"]>(
    (host, page) => {
      setRegistry((current) => {
        const sessions = updateSidebarSession(current.sessions, host, (session) => ({
          ...session,
          activeSurface: "widget",
          widgetPage: page,
        }));
        return {
          ...current,
          activeHost: current.activeHost ?? host,
          sessions,
          openSessionKeys: openSidebarSession(current.openSessionKeys, sessions, host),
        };
      });
    },
    []
  );

  const selectWidgetPage = useCallback<ChatSidebarContextValue["selectWidgetPage"]>(
    (host) => {
      setRegistry((current) => {
        const key = chatSidebarHostKey(host);
        const session = current.sessions.get(key);
        if (!session?.widgetPage) return current;
        const sessions = new Map(current.sessions);
        touchSidebarSession(sessions, key, { ...session, activeSurface: "widget" });
        return { ...current, sessions };
      });
    },
    []
  );

  const closeWidgetPage = useCallback<ChatSidebarContextValue["closeWidgetPage"]>(
    (host) => {
      setRegistry((current) => {
        const key = chatSidebarHostKey(host);
        const session = current.sessions.get(key);
        if (!session?.widgetPage) return current;
        const sessions = new Map(current.sessions);
        touchSidebarSession(sessions, key, { ...session, widgetPage: undefined });
        return finishSidebarTabClose(current, sessions, host);
      });
    },
    []
  );

  const selectHistoryPage = useCallback<ChatSidebarContextValue["selectHistoryPage"]>(
    (host, pageId) => {
      setRegistry((current) => {
        const key = chatSidebarHostKey(host);
        const session = current.sessions.get(key);
        if (!session?.historyPages?.some((page) => page.id === pageId)) return current;
        const sessions = new Map(current.sessions);
        touchSidebarSession(sessions, key, {
          ...session,
          activeSurface: "history",
          activeHistoryPageId: pageId,
        });
        return { ...current, sessions };
      });
    },
    []
  );

  const closeHistoryPage = useCallback<ChatSidebarContextValue["closeHistoryPage"]>(
    (host, pageId) => {
      setRegistry((current) => {
        const key = chatSidebarHostKey(host);
        const session = current.sessions.get(key);
        const index =
          session?.historyPages?.findIndex((page) => page.id === pageId) ?? -1;
        if (!session || index < 0) return current;
        const historyPages = session.historyPages!.filter((page) => page.id !== pageId);
        const closingActive =
          session.activeSurface === "history" && session.activeHistoryPageId === pageId;
        const sessions = new Map(current.sessions);
        const activeHistoryPageId =
          session.activeHistoryPageId === pageId
            ? historyPages[Math.min(index, historyPages.length - 1)]?.id
            : session.activeHistoryPageId;
        const activeSurface =
          closingActive && !historyPages.length
            ? session.browserPages.length
              ? "browser"
              : session.chats.length
                ? "chat"
                : "drive"
            : session.activeSurface;
        touchSidebarSession(sessions, key, {
          ...session,
          historyPages,
          activeHistoryPageId,
          activeSurface,
        });
        return finishSidebarTabClose(current, sessions, host);
      });
    },
    []
  );

  const updateBrowserPage = useCallback<ChatSidebarContextValue["updateBrowserPage"]>(
    (host, pageId, patch) => {
      if (patch.url && openMiniAppRunLink(patch.url)) return;
      setRegistry((current) => {
        const sessions = updateBrowserPageInRegistry(
          current.sessions,
          host,
          pageId,
          patch,
          true
        );
        if (sessions === current.sessions) return current;
        return {
          ...current,
          openSessionKeys: pruneOpenSidebarSessions(current.openSessionKeys, sessions),
          sessions,
        };
      });
    },
    []
  );

  const updateBrowserPageMetadata = useCallback<
    ChatSidebarContextValue["updateBrowserPageMetadata"]
  >((host, pageId, patch) => {
    setRegistry((current) => {
      const sessions = updateBrowserPageInRegistry(
        current.sessions,
        host,
        pageId,
        patch,
        false
      );
      return sessions === current.sessions ? current : { ...current, sessions };
    });
  }, []);

  const setWidth = useCallback<ChatSidebarWidthContextValue["setWidth"]>(
    (nextWidth) => {
      // The upper bound is dynamic (product route minimum) and enforced by the
      // sidebar itself; keep the floor here.
      setWidthState(Math.max(Math.round(nextWidth), commaChatSidebarMinWidth));
    },
    []
  );

  const activeSession = registry.activeHost
    ? registry.sessions.get(chatSidebarHostKey(registry.activeHost))
    : undefined;
  const isOpen = Boolean(
    registry.activeHost &&
    activeSession &&
    registry.openSessionKeys.has(chatSidebarHostKey(registry.activeHost))
  );
  const actions = useMemo<ChatSidebarActions>(
    () => ({
      addBrowserTab,
      closeBrowserPage,
      closeChat,
      closeDrivePreview,
      closeHistoryPage,
      closeChangesPage,
      closeScreenPage,
      closeAppPage,
      closeStillfailPreview,
      closeMailPreview,
      closeAgentBrowser,
      closeAscPage,
      duplicateBrowserPage,
      getActiveHost,
      getSessionForHost,
      getNativeBrowserCapacityBlockedEpoch,
      openBrowser,
      openChat,
      openDrivePreview,
      openFilePreview,
      selectFilePreview,
      closeFilePreview,
      openSessionHistory,
      openCodingChanges,
      openScreen,
      openApp,
      openStillfailPreview,
      openMailPreview,
      openAgentBrowser,
      openAscPage,
      openAscInActiveHost,
      openWhiteboard,
      openWidgetPage,
      registerHost,
      registerPendingHost,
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
      closeWhiteboard,
      closeWidgetPage,
      setTabPinned,
      toggle,
      toggleActive,
      trailingRef,
      updateBrowserPage,
      updateBrowserPageMetadata,
      updateStillfailPreviewTitle,
      updateMailPreviewTitle,
      updateWhiteboardTitle,
    }),
    [
      addBrowserTab,
      closeBrowserPage,
      closeChat,
      closeDrivePreview,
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
      getActiveHost,
      getSessionForHost,
      getNativeBrowserCapacityBlockedEpoch,
      openBrowser,
      openChat,
      openDrivePreview,
      openFilePreview,
      selectFilePreview,
      closeFilePreview,
      openSessionHistory,
      openCodingChanges,
      openScreen,
      openApp,
      openStillfailPreview,
      openMailPreview,
      openAgentBrowser,
      openAscPage,
      openAscInActiveHost,
      openWhiteboard,
      openWidgetPage,
      registerHost,
      registerPendingHost,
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
      toggle,
      toggleActive,
      updateBrowserPage,
      updateWhiteboardTitle,
      updateBrowserPageMetadata,
      updateStillfailPreviewTitle,
      updateMailPreviewTitle,
    ]
  );
  const value = useMemo<ChatSidebarContextValue>(
    () => ({
      ...actions,
      activeHost: registry.activeHost,
      activeSession,
      canOpenChildChat: (host) =>
        registry.commaCenterLineage.has(chatSidebarHostKey(host)),
      isOpen,
      nativeBrowserCapacityEpoch,
      nativeBrowserStates,
    }),
    [
      actions,
      activeSession,
      isOpen,
      nativeBrowserCapacityEpoch,
      nativeBrowserStates,
      registry.activeHost,
      registry.commaCenterLineage,
    ]
  );
  const widthValue = useMemo<ChatSidebarWidthContextValue>(
    () => ({ setWidth, width }),
    [setWidth, width]
  );

  return (
    <ChatSidebarActionsContext.Provider value={actions}>
      <ChatSidebarOpenContext.Provider value={isOpen}>
        <ChatSidebarContext.Provider value={value}>
          <ChatSidebarWidthContext.Provider value={widthValue}>
            {children}
          </ChatSidebarWidthContext.Provider>
        </ChatSidebarContext.Provider>
      </ChatSidebarOpenContext.Provider>
    </ChatSidebarActionsContext.Provider>
  );
}

export function useChatSidebarWidth() {
  const context = useContext(ChatSidebarWidthContext);
  if (!context) {
    throw new Error("useChatSidebarWidth must be used within ChatSidebarProvider");
  }
  return context;
}

export function useChatSidebar() {
  const context = useContext(ChatSidebarContext);
  if (!context) {
    throw new Error("useChatSidebar must be used within ChatSidebarProvider");
  }
  return context;
}

export function useOptionalChatSidebar() {
  return useContext(ChatSidebarContext);
}

/** The sidebar's actions alone, for a surface that does not show the sidebar's state. */
export function useChatSidebarActions() {
  const context = useContext(ChatSidebarActionsContext);
  if (!context) {
    throw new Error("useChatSidebarActions must be used within ChatSidebarProvider");
  }
  return context;
}

export function useOptionalChatSidebarActions() {
  return useContext(ChatSidebarActionsContext);
}

/** Whether the sidebar is open; false outside a sidebar's provider. */
export function useChatSidebarOpen() {
  return useContext(ChatSidebarOpenContext);
}

/**
 * Registers the route's conversation as the sidebar host. `awaitingHost`: the
 * route will have a host once its conversation loads, so a sidebar the reader
 * opens before then is kept open, as this route's, when the host arrives.
 */
export function useRegisterChatSidebarHost(
  host: ChatSidebarHost | undefined,
  options?: { awaitingHost?: boolean | undefined; commaCenter?: boolean | undefined }
) {
  const { registerHost, registerPendingHost } = useChatSidebarActions();
  const [owner] = useState(() => ({}));
  const conversationId = host?.conversationId;
  const groupId = host?.groupId;
  const workspaceId = host?.workspaceId;
  const awaitingHost = options?.awaitingHost === true;
  const commaCenter = options?.commaCenter === true;

  useLayoutEffect(() => {
    if (!conversationId || !groupId || !workspaceId) {
      return awaitingHost ? registerPendingHost(owner) : undefined;
    }
    return registerHost(
      { conversationId, groupId, workspaceId },
      { commaCenter, owner }
    );
  }, [
    awaitingHost,
    conversationId,
    commaCenter,
    groupId,
    owner,
    registerHost,
    registerPendingHost,
    workspaceId,
  ]);
}

/**
 * Registers a sidebar host when inside `ChatSidebarProvider`, and safely no-ops
 * when rendered standalone without one (e.g. isolated route tests).
 */
export function useOptionalRegisterChatSidebarHost(
  host: ChatSidebarHost | undefined,
  options?: { awaitingHost?: boolean | undefined; commaCenter?: boolean | undefined }
) {
  const actions = useOptionalChatSidebarActions();
  const [owner] = useState(() => ({}));
  const conversationId = host?.conversationId;
  const groupId = host?.groupId;
  const workspaceId = host?.workspaceId;
  const awaitingHost = options?.awaitingHost === true;
  const commaCenter = options?.commaCenter === true;

  useLayoutEffect(() => {
    if (!actions) return undefined;
    if (!conversationId || !groupId || !workspaceId) {
      return awaitingHost ? actions.registerPendingHost(owner) : undefined;
    }
    return actions.registerHost(
      { conversationId, groupId, workspaceId },
      { commaCenter, owner }
    );
  }, [actions, awaitingHost, conversationId, commaCenter, groupId, owner, workspaceId]);
}

export function chatSidebarHostKey(host: ChatSidebarHost) {
  return JSON.stringify([host.groupId, host.conversationId]);
}

export function chatSidebarBrowserPageSessionId(hostKey: string, pageId: string) {
  return `${hostKey}::${pageId}`;
}

export function browserPageLabel(page: ChatSidebarBrowserPage, newTab: string) {
  if (page.title?.trim()) return page.title.trim();
  if (!page.url) return newTab;
  try {
    return new URL(page.url).hostname || page.url;
  } catch {
    return page.url;
  }
}

function createBrowserPageId() {
  return globalThis.crypto?.randomUUID?.() ?? `page-${randomHex()}`;
}

/** 128 random bits as hex, where randomUUID is missing (outside a secure context). */
function randomHex() {
  const bytes = globalThis.crypto.getRandomValues(new Uint8Array(16));
  return Array.from(bytes, (byte) => byte.toString(16).padStart(2, "0")).join("");
}

function createBlankBrowserPage(): ChatSidebarBrowserPage {
  return {
    id: createBrowserPageId(),
    navigationRevision: 0,
    url: "",
  };
}

function openRequestedBrowserTab(
  current: ChatSidebarRegistry,
  tabId: string,
  requestedUrl: string
): ChatSidebarRegistry {
  const url = safeBrowserUrl(requestedUrl);
  if (!url) return current;
  for (const session of current.sessions.values()) {
    if (session.browserPages.some((page) => page.id === tabId)) return current;
  }

  const host = current.activeHost ?? globalBrowserHost;
  const page: ChatSidebarBrowserPage = {
    id: tabId,
    navigationRevision: 1,
    url,
  };
  const sessions = updateSidebarSession(
    current.sessions,
    host,
    (session) => ({
      ...session,
      activeBrowserPageId: tabId,
      activeSurface: "browser",
      browserPages: [...session.browserPages, page],
    }),
    tabId
  );
  return {
    ...current,
    activeHost: host,
    openSessionKeys: openSidebarSession(current.openSessionKeys, sessions, host),
    sessions,
  };
}

function closeBrowserPageInRegistry(
  current: ChatSidebarRegistry,
  key: string,
  pageId: string
): ChatSidebarRegistry {
  const session = current.sessions.get(key);
  if (!session) return current;
  const pageIndex = session.browserPages.findIndex((page) => page.id === pageId);
  if (pageIndex < 0) return current;

  const browserPages = session.browserPages.filter((page) => page.id !== pageId);
  const sessions = new Map(current.sessions);
  sessions.delete(key);

  if (
    browserPages.length === 0 &&
    !session.chats.length &&
    session.drivePreviews.length === 0 &&
    !session.historyPages?.length &&
    !session.filePreviews?.length &&
    !session.screenPages?.length &&
    !session.changesPages?.length &&
    !session.appPages?.length &&
    !session.stillfailPreviews?.length &&
    !session.mailPreviews?.length &&
    !session.agentBrowsers?.length &&
    !session.ascPages?.length &&
    !session.whiteboardPages?.length &&
    !session.widgetPage
  ) {
    touchSidebarSession(sessions, key, emptySession());
    return finishSidebarTabCloseForKey(current, sessions, key);
  }

  const closingActive =
    session.activeSurface === "browser" && session.activeBrowserPageId === pageId;
  let activeBrowserPageId = session.activeBrowserPageId;
  let activeSurface = session.activeSurface;

  if (browserPages.length === 0) {
    activeBrowserPageId = undefined;
    if (closingActive)
      activeSurface = session.chats.length
        ? "chat"
        : session.drivePreviews.length
          ? "drive"
          : "history";
  } else if (closingActive) {
    const next =
      browserPages[Math.min(pageIndex, browserPages.length - 1)] ?? browserPages[0];
    activeBrowserPageId = next?.id;
    activeSurface = "browser";
  } else if (
    activeBrowserPageId &&
    !browserPages.some((page) => page.id === activeBrowserPageId)
  ) {
    activeBrowserPageId = browserPages[0]?.id;
  }

  touchSidebarSession(sessions, key, {
    ...session,
    activeBrowserPageId,
    activeSurface,
    browserPages,
  });
  return finishSidebarTabCloseForKey(current, sessions, key);
}

/**
 * Closes the browser page Main asked for by its tab id (an agent's
 * `close-tab`), the same way the person closing that tab does. A tab id is
 * the page id the renderer handed Main when it opened the page, so it names
 * at most one page; one that is already gone leaves the registry unchanged.
 */
function closeRequestedBrowserTab(
  current: ChatSidebarRegistry,
  tabId: string
): ChatSidebarRegistry {
  for (const [key, session] of current.sessions) {
    if (!session.browserPages.some((page) => page.id === tabId)) continue;
    // The person's close unpins the tab first; do the same.
    const pinnedTabIds = session.pinnedTabIds?.filter((id) => id !== tabId);
    const unpinned =
      pinnedTabIds?.length === session.pinnedTabIds?.length
        ? current
        : {
            ...current,
            sessions: new Map(current.sessions).set(key, { ...session, pinnedTabIds }),
          };
    return closeBrowserPageInRegistry(unpinned, key, tabId);
  }
  return current;
}

/**
 * Hands the open global sidebar to `host` when it has no sidebar of its own:
 * the reader opened it on this route before the route's host had loaded.
 */
function adoptGlobalSidebar(
  current: ChatSidebarRegistry,
  host: ChatSidebarHost
): ChatSidebarRegistry {
  const globalKey = chatSidebarHostKey(globalBrowserHost);
  const key = chatSidebarHostKey(host);
  const session = current.sessions.get(globalKey);
  if (
    !session ||
    !current.openSessionKeys.has(globalKey) ||
    current.sessions.has(key)
  ) {
    return current;
  }
  const screenPages = session.screenPages;
  const adoptedSession: ChatSidebarSession = screenPages?.some(
    (page) => !page.host || sameChatSidebarHost(page.host, globalBrowserHost)
  )
    ? {
        ...session,
        screenPages: screenPages.map((page) =>
          !page.host || sameChatSidebarHost(page.host, globalBrowserHost)
            ? { ...page, host }
            : page
        ),
      }
    : session;
  const sessions = new Map(current.sessions);
  sessions.delete(globalKey);
  sessions.set(key, adoptedSession);
  const openSessionKeys = new Set(current.openSessionKeys);
  openSessionKeys.delete(globalKey);
  openSessionKeys.add(key);
  return { ...current, openSessionKeys, sessions };
}

function sameChatSidebarHost(
  left: ChatSidebarHost | undefined,
  right: ChatSidebarHost
) {
  return (
    left?.groupId === right.groupId && left.conversationId === right.conversationId
  );
}

function addLineage(
  current: ReadonlySet<string>,
  host: ChatSidebarHost
): ReadonlySet<string> {
  const key = chatSidebarHostKey(host);
  const lineage = new Set(current);
  lineage.delete(key);
  lineage.add(key);
  while (lineage.size > maxRememberedCommaLineageChats) {
    const oldestKey = lineage.values().next().value;
    if (typeof oldestKey !== "string") break;
    lineage.delete(oldestKey);
  }
  return lineage;
}

function updateSidebarSession(
  current: ReadonlyMap<string, ChatSidebarSession>,
  host: ChatSidebarHost,
  update: (session: ChatSidebarSession) => ChatSidebarSession,
  admissionPageId?: string
) {
  const key = chatSidebarHostKey(host);
  const sessions = new Map(current);
  const closeBeforeOpenSessionIds: string[] = [];
  const existing = sessions.get(key) ?? emptySession();
  touchSidebarSession(sessions, key, update(existing));
  while (sessions.size > maxBrowserSidebarSessionsPerOwner) {
    const oldestKey = sessions.keys().next().value;
    if (typeof oldestKey !== "string") break;
    const oldestSession = sessions.get(oldestKey);
    for (const page of oldestSession?.browserPages ?? []) {
      if (!page.url) continue;
      closeBeforeOpenSessionIds.push(
        chatSidebarBrowserPageSessionId(oldestKey, page.id)
      );
    }
    sessions.delete(oldestKey);
  }
  return limitBrowserPageSessions(
    sessions,
    admissionPageId
      ? { closeBeforeOpenSessionIds, hostKey: key, pageId: admissionPageId }
      : undefined
  );
}

// Map iteration order is the host LRU. Every successful product mutation
// removes and reinserts its host; observation-only native metadata must retain
// the existing position.
function touchSidebarSession(
  sessions: Map<string, ChatSidebarSession>,
  hostKey: string,
  session: ChatSidebarSession
) {
  sessions.delete(hostKey);
  sessions.set(hostKey, session);
}

function finishSidebarTabClose(
  current: ChatSidebarRegistry,
  sessions: ReadonlyMap<string, ChatSidebarSession>,
  host: ChatSidebarHost
): ChatSidebarRegistry {
  return finishSidebarTabCloseForKey(current, sessions, chatSidebarHostKey(host));
}

function finishSidebarTabCloseForKey(
  current: ChatSidebarRegistry,
  sessions: ReadonlyMap<string, ChatSidebarSession>,
  key: string
): ChatSidebarRegistry {
  const session = sessions.get(key);
  const hasTabs =
    session &&
    (session.browserPages.length > 0 ||
      session.chats.length > 0 ||
      session.drivePreviews.length > 0 ||
      (session.historyPages?.length ?? 0) > 0 ||
      (session.filePreviews?.length ?? 0) > 0 ||
      (session.screenPages?.length ?? 0) > 0 ||
      (session.changesPages?.length ?? 0) > 0 ||
      (session.appPages?.length ?? 0) > 0 ||
      (session.stillfailPreviews?.length ?? 0) > 0 ||
      (session.mailPreviews?.length ?? 0) > 0 ||
      (session.agentBrowsers?.length ?? 0) > 0 ||
      (session.ascPages?.length ?? 0) > 0 ||
      (session.whiteboardPages?.length ?? 0) > 0 ||
      session.widgetPage !== undefined);
  if (hasTabs || !current.openSessionKeys.has(key)) return { ...current, sessions };
  const openSessionKeys = new Set(current.openSessionKeys);
  openSessionKeys.delete(key);
  return { ...current, openSessionKeys, sessions };
}

function openSidebarSession(
  current: ReadonlySet<string>,
  sessions: ReadonlyMap<string, ChatSidebarSession>,
  host: ChatSidebarHost
) {
  const openSessionKeys = new Set(current);
  openSessionKeys.add(chatSidebarHostKey(host));
  return pruneOpenSidebarSessions(openSessionKeys, sessions);
}

function pruneOpenSidebarSessions(
  current: ReadonlySet<string>,
  sessions: ReadonlyMap<string, ChatSidebarSession>
) {
  const openSessionKeys = new Set(current);
  for (const key of openSessionKeys) {
    if (!sessions.has(key)) openSessionKeys.delete(key);
  }
  return openSessionKeys;
}

function updateBrowserPageInRegistry(
  current: ReadonlyMap<string, ChatSidebarSession>,
  host: ChatSidebarHost,
  pageId: string,
  patch: Partial<Pick<ChatSidebarBrowserPage, "title" | "url">>,
  navigationIntent: boolean
) {
  const key = chatSidebarHostKey(host);
  const session = current.get(key);
  if (!session) return current;
  const pageIndex = session.browserPages.findIndex((page) => page.id === pageId);
  if (pageIndex < 0) return current;
  const page = session.browserPages[pageIndex];
  if (!page) return current;

  const parsedUrl = patch.url === undefined ? undefined : safeBrowserUrl(patch.url);
  const nextUrl = parsedUrl ?? page.url;
  const nextTitle = patch.title === undefined ? page.title : patch.title;
  const shouldNavigate = navigationIntent && parsedUrl !== undefined;
  if (!shouldNavigate && nextUrl === page.url && nextTitle === page.title) {
    return current;
  }

  const browserPages = session.browserPages.slice();
  browserPages[pageIndex] = {
    ...page,
    title: nextTitle,
    url: nextUrl,
    navigationRevision: shouldNavigate
      ? page.navigationRevision + 1
      : page.navigationRevision,
  };
  const sessions = new Map(current);
  touchSidebarSession(sessions, key, { ...session, browserPages });
  return limitBrowserPageSessions(
    sessions,
    shouldNavigate && page.url === "" && nextUrl !== ""
      ? { closeBeforeOpenSessionIds: [], hostKey: key, pageId }
      : undefined
  );
}

function hasBrowserPageSession(
  sessions: ReadonlyMap<string, ChatSidebarSession>,
  sessionId: string
) {
  for (const [hostKey, session] of sessions) {
    if (
      session.browserPages.some(
        (page) => chatSidebarBrowserPageSessionId(hostKey, page.id) === sessionId
      )
    ) {
      return true;
    }
  }
  return false;
}

function updateBrowserPageFromNativeState(
  current: ChatSidebarRegistry,
  sessionId: string,
  state: BrowserSidebarState
): ChatSidebarRegistry {
  for (const [hostKey, session] of current.sessions) {
    const pageIndex = session.browserPages.findIndex(
      (page) => chatSidebarBrowserPageSessionId(hostKey, page.id) === sessionId
    );
    if (pageIndex < 0) continue;
    const page = session.browserPages[pageIndex];
    if (!page) return current;

    const nextUrl = state.url && state.url !== page.url ? state.url : page.url;
    const nextTitle = state.title === undefined ? page.title : state.title;
    // An active page reports its current icon, so a missing one clears it; an
    // inactive page reports nothing and keeps the last icon.
    const nextFavicon = state.active ? state.favicon : page.favicon;
    if (
      nextUrl === page.url &&
      nextTitle === page.title &&
      nextFavicon === page.favicon
    ) {
      return current;
    }

    const browserPages = session.browserPages.slice();
    browserPages[pageIndex] = {
      ...page,
      favicon: nextFavicon,
      title: nextTitle,
      url: nextUrl,
    };
    const sessions = new Map(current.sessions);
    // Native metadata is observation, not product activity, so preserve this
    // host's existing LRU position.
    sessions.set(hostKey, { ...session, browserPages });
    return { ...current, sessions };
  }
  return current;
}

function limitBrowserPageSessions(
  current: ReadonlyMap<string, ChatSidebarSession>,
  admission?: {
    closeBeforeOpenSessionIds: string[];
    hostKey: string;
    pageId: string;
  }
) {
  const openedPages = Array.from(current, ([hostKey, session]) =>
    session.browserPages
      .map((page) => ({ hostKey, page }))
      .filter(({ page }) => Boolean(page.url))
  ).flat();
  const overflow = openedPages.length - maxBrowserSidebarSessionsPerOwner;
  if (overflow <= 0) {
    return attachBrowserPageAdmissionFence(current, admission);
  }

  const evictionCandidates = [
    ...openedPages.filter(
      ({ hostKey, page }) => current.get(hostKey)?.activeBrowserPageId !== page.id
    ),
    ...openedPages.filter(
      ({ hostKey, page }) => current.get(hostKey)?.activeBrowserPageId === page.id
    ),
  ];
  const evictedPageIdsByHost = new Map<string, Set<string>>();
  for (const { hostKey, page } of evictionCandidates.slice(0, overflow)) {
    admission?.closeBeforeOpenSessionIds.push(
      chatSidebarBrowserPageSessionId(hostKey, page.id)
    );
    const pageIds = evictedPageIdsByHost.get(hostKey) ?? new Set<string>();
    pageIds.add(page.id);
    evictedPageIdsByHost.set(hostKey, pageIds);
  }

  const sessions = new Map(current);
  for (const [hostKey, evictedPageIds] of evictedPageIdsByHost) {
    const session = sessions.get(hostKey);
    if (!session) continue;
    const activePageIndex = session.browserPages.findIndex(
      (page) => page.id === session.activeBrowserPageId
    );
    const browserPages = session.browserPages.filter(
      (page) => !evictedPageIds.has(page.id)
    );
    if (
      browserPages.length === 0 &&
      !session.chats.length &&
      session.drivePreviews.length === 0 &&
      !session.historyPages?.length &&
      !session.filePreviews?.length &&
      !session.screenPages?.length &&
      !session.changesPages?.length &&
      !session.appPages?.length &&
      !session.stillfailPreviews?.length &&
      !session.mailPreviews?.length &&
      !session.agentBrowsers?.length &&
      !session.ascPages?.length &&
      !session.whiteboardPages?.length &&
      !session.widgetPage
    ) {
      sessions.delete(hostKey);
      continue;
    }

    const activeBrowserPageRemoved =
      session.activeBrowserPageId !== undefined &&
      evictedPageIds.has(session.activeBrowserPageId);
    const activeBrowserPageId =
      browserPages.length === 0
        ? undefined
        : activeBrowserPageRemoved
          ? (browserPages[Math.min(activePageIndex, browserPages.length - 1)]?.id ??
            browserPages[0]?.id)
          : (session.activeBrowserPageId ?? browserPages[0]?.id);
    sessions.set(hostKey, {
      ...session,
      activeBrowserPageId,
      activeSurface:
        session.activeSurface === "browser" && browserPages.length === 0
          ? session.chats.length
            ? "chat"
            : session.drivePreviews.length
              ? "drive"
              : "history"
          : session.activeSurface,
      browserPages,
    });
  }
  return attachBrowserPageAdmissionFence(sessions, admission);
}

function attachBrowserPageAdmissionFence(
  current: ReadonlyMap<string, ChatSidebarSession>,
  admission:
    | {
        closeBeforeOpenSessionIds: string[];
        hostKey: string;
        pageId: string;
      }
    | undefined
) {
  if (!admission || admission.closeBeforeOpenSessionIds.length === 0) {
    return current;
  }
  const session = current.get(admission.hostKey);
  const pageIndex = session?.browserPages.findIndex(
    (page) => page.id === admission.pageId
  );
  if (!session || pageIndex === undefined || pageIndex < 0) return current;
  const page = session.browserPages[pageIndex];
  if (!page) return current;

  const browserPages = session.browserPages.slice();
  browserPages[pageIndex] = {
    ...page,
    closeBeforeOpenSessionIds: Array.from(
      new Set([
        ...(page.closeBeforeOpenSessionIds ?? []),
        ...admission.closeBeforeOpenSessionIds,
      ])
    ),
  };
  const sessions = new Map(current);
  sessions.set(admission.hostKey, { ...session, browserPages });
  return sessions;
}

function safeBrowserUrl(value: string) {
  try {
    const url = new URL(value);
    return url.protocol === "http:" || url.protocol === "https:"
      ? url.toString()
      : undefined;
  } catch {
    return undefined;
  }
}
