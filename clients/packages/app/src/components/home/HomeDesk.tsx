import type {
  Collaboration,
  TaskRequestContact,
  UpcomingMeetingItem,
} from "@comma/core/contract";
import { formatDate, formatRelativeDate, type CommaLocale } from "@comma/i18n";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import type {
  RecommendationBriefOption,
  RecommendationEnvelope,
} from "@comma/recommendation-contract";
import { uiClock, type CancelUiTimer } from "@comma/ui/clock";
import {
  ArrowUpIcon,
  ArrowUpRightIcon,
  BubbleAlertIcon,
  CalendarRepeatIcon,
  ChatBubbleIcon,
  CheckLargeIcon,
  CircleCheckIcon,
  LoadingCircleIcon,
  MoreHorizontalIcon,
  ReloadIcon,
  XIcon,
} from "@comma/ui/components/icons";
import {
  LinkContextMenu,
  Menu,
  MenuItem,
  MenuPopover,
  MenuSeparator,
  MenuTrigger,
  type LinkContextMenuAction,
  useTextEditContextMenuState,
} from "@comma/ui/components/menu";
import { ScrollArea } from "@comma/ui/components/scroll-area";
import { copyWithFeedback } from "@comma/ui/components/toast";
import { Tooltip } from "@comma/ui/components/tooltip";
import {
  memo,
  useCallback,
  useEffect,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  type KeyboardEvent,
  type MouseEvent,
  type ReactNode,
  type RefObject,
} from "react";
import { Button as AriaButton } from "react-aria-components";
import {
  copyTextToClipboard,
  openUrlInExternalBrowser,
  resolveHttpLinkFromEventTarget,
} from "../chat/thread/inline/linkActions";
import { normalizeTimestamp } from "../inbox/InboxGroup";
import { LinkProviderIcon } from "../links/linkPreviewCards";
import { useAvatarUrl } from "../useProfileAvatarUrl";
import {
  briefingGreeting,
  RecommendationsNoBriefing,
} from "../recommendations/briefingShared";
import { RouteSplit, useSidebarShown } from "../shell/RouteSplit";
import { readShownSidebar, subscribeShownSidebar } from "../shell/shownSidebar";
import { setSidebarFolded } from "../shell/sidebarPreferences";
import {
  commaHomeRailFoldsOpen,
  commaHomeThreadCanvasWidth,
  homeThreadFitsBeside,
} from "../shellGeometry";
import {
  HomeThreadDrawer,
  useHomeThreadInDrawer,
} from "../router-threads/RouterThreadSidebar";
import { HomeThreadResizeHandle } from "../router-threads/HomeThreadResizeHandle";
import {
  readHomeThreadWidth,
  saveHomeThreadWidth,
} from "../router-threads/homeThreadWidth";
import { useRouterThreadHost } from "../router-threads/routerThreadHost";
import { useOnboardingOpen } from "../onboarding/onboardingPresence";
import type { TaskViewModel } from "../tasks/useWorkspaceTasks";
import { subscribeHomeDeckOpen } from "./homeDeskCollapse";
import { homeLayoutKey } from "./spaces/homeLayoutAdapter";
import type { HomeWidgetRecord } from "./spaces/homeLayoutModel";
import { useWidgetFocus } from "./spaces/widgetFocus";
import type { SendToComma } from "./spaces/widgetRequest";
import { HomeDeskReminders } from "./HomeDeskReminders";
import {
  holdDeckGlance,
  playDeckCardEnter,
  playDeckCardExit,
  playDeckGlanceArrive,
  useDeckSwipe,
  useLeavingNote,
  type DeckCardEnter,
} from "./homeDeckMotion";
import {
  HomeLayout,
  HomeRail,
  HomeRailFoldProvider,
  type CommaHomeRailState,
} from "./HomeRailFolds";
import { HomeDecidePane, homeDecideMinWidth, useSteadyOrder } from "./HomeDecidePane";
import { HomeReel, type HomeReelStage } from "./HomeReel";
import {
  HomeEditableDraft,
  HomeFieldDiffTable,
  HomeReviewProse,
  HomeReviewResult,
} from "./HomeReviewContent";
import {
  buildReviewExecutePrompt,
  cleanRecommendationText,
  formatOriginRelationship,
  originRelationshipTone,
  resolveBriefPrimaryLabel,
  reviewPromptBeyondTitle,
  stripDuplicateAuthorPrefix,
  type HomeReviewItem,
  type OriginRelationshipTone,
} from "./homeReviewModels";

export interface StagedRouterContext {
  id: string;
  label: string;
  text: string;
}

/** The member's briefing as the core reads it (the `recommendations` topic). */
export interface HomeDeskBriefing {
  /** The member's sources are being looked for. */
  discovering: boolean;
  /** Absent until the first read answers, or when it cannot be read. */
  envelope: RecommendationEnvelope | undefined;
}

export interface HomeDeskProps {
  /**
   * The member's briefing, where the workspace has one. With no snapshot yet,
   * an empty deck says what it waits for, as the Routines rail does; absent,
   * an empty deck is cleared.
   */
  briefing?: HomeDeskBriefing | undefined;
  /** Whether a calendar source is connected via the server's upcoming-meetings feed. */
  calendarConnected?: boolean | undefined;
  /** Signed-in member's name for the left greeting column on Home. */
  greetingName?: string | undefined;
  items: readonly HomeReviewItem[];
  /** Opens where the member connects the apps a briefing is made from. */
  onConnectApps?: (() => void) | undefined;
  onDiscuss?:
    | ((
        item: HomeReviewItem,
        editedText?: string,
        selectedOption?: RecommendationBriefOption
      ) => void)
    | undefined;
  onDismiss?: ((item: HomeReviewItem) => Promise<boolean> | void) | undefined;
  onExecute: (
    item: HomeReviewItem,
    editedText?: string,
    selectedOption?: RecommendationBriefOption
  ) => Promise<void> | void;
  /** Opens a card's Task on its own page (Cmd/Ctrl-click on its Details). */
  onOpenTaskPage?: ((task: TaskViewModel) => void) | undefined;
  /** Opens the Tasks page. */
  onOpenTasks?: (() => void) | undefined;
  /** Opens a collaboration hosted by another person (or Inbox for an unanswered invite). */
  onOpenCollaboration?: ((collaboration: Collaboration) => void) | undefined;
  /** Closes an open hosted collaborative Task (sets its status to cancelled). */
  onCloseCollaboration?:
    | ((task: TaskViewModel) => Promise<boolean> | boolean | void)
    | undefined;
  /** Leaves an active collaboration hosted by another person. */
  onLeaveCollaboration?:
    | ((collaboration: Collaboration) => Promise<boolean> | boolean | void)
    | undefined;
  onOpenSource?: ((item: HomeReviewItem) => void) | undefined;
  onOpenUrl?:
    | ((url: string, options?: { sourceId?: string | undefined }) => void)
    | undefined;
  /**
   * Sends words to Router Chat. With it, a card in the reel takes the
   * reader's words for Comma at its foot (they go with what the card is
   * about) instead of staging its prompt in the composer.
   */
  onAskRouter?: SendToComma | undefined;
  /** Opens a widget's page beside the chat. */
  onOpenWidget?: ((widget: HomeWidgetRecord) => void) | undefined;
  /** Opens a Task beside Home (a Task card's Reply); the Task page where Home cannot. */
  onPreviewTask?: ((task: TaskViewModel) => void) | undefined;
  /** Active/invited collaborations hosted by other people for Home's left daily reminders panel. */
  collaborations?: readonly Collaboration[] | undefined;
  /** Signed-in member's user ID, used to omit self from collaboration participant summaries. */
  currentUserId?: string | undefined;
  /** Known People contacts used to resolve collaborator display names in Home's left panel. */
  people?: readonly TaskRequestContact[] | undefined;
  /** Whether People (collaborations) is enabled for the active workspace. */
  peopleEnabled?: boolean | undefined;
  /** Active workspace Tasks shown in Home's left daily reminders panel. */
  tasks?: readonly TaskViewModel[] | undefined;
  /** Direct calendar meetings from bound calendar plugins (Google Calendar, Outlook). */
  upcomingMeetings?: readonly UpcomingMeetingItem[] | undefined;
  /** Whether the direct calendar meetings request failed. */
  upcomingMeetingsError?: boolean | undefined;
  /** Whether the direct calendar meetings request is still loading. */
  upcomingMeetingsLoading?: boolean | undefined;
  /**
   * Optional embedded Router Chat renderer (legacy two-hemisphere mode).
   * When omitted, Home renders the left greeting column beside the Decision Desk
   * while Router Chat lives in the persistent bottom-right floating launcher.
   */
  renderRouterChat?:
    | ((opts: {
        activeItemId?: string | undefined;
        deckCollapsed: boolean;
        focusItem: (id: string) => void;
        isEmptyWorkspace: boolean;
        onClearStagedContext: () => void;
        onToggleDeck: () => void;
        stagedContext?: StagedRouterContext | undefined;
      }) => ReactNode)
    | undefined;
  /**
   * The result a Task waiting for review is decided on, drawn in its card when
   * the card has no summary of its own (the Task list carries no message text).
   * `active`: the deck window is open, so the preview may read; `eager`: the
   * card reads without being asked (the deck's card on top always does);
   * `openDetail` opens the Task beside Home.
   */
  renderTaskPreview?:
    | ((opts: {
        active: boolean;
        eager: boolean;
        item: HomeReviewItem;
        openDetail: () => void;
        task: TaskViewModel;
      }) => ReactNode)
    | undefined;
  /**
   * The texts staged in Router Chat's composer now. A card's chat button is
   * lit while what it staged is still there, and goes out once the reader
   * removes it, expands it into the field or sends it.
   */
  stagedPromptTexts?: ReadonlySet<string> | undefined;
  /** Asks for a new briefing (`recommendations.refresh`); absent where the workspace has none. */
  onRefreshBriefing?: (() => void) | undefined;
  /** A briefing is being generated: the refresh control spins and waits. */
  isRefreshingBriefing?: boolean | undefined;
  /** Nothing to refresh from (no source enabled). */
  refreshBriefingDisabled?: boolean | undefined;
  /** Whether the Home surface is currently visible (not hidden behind another route). */
  surfaceActive?: boolean | undefined;
  workspaceId: string;
}

/**
 * What the reader just settled, said once above the feed. Only what can still
 * be taken back offers Undo: a dismiss not yet sent. An
 * approval or a message sent to Comma cannot be, so it says so and fades.
 */
type SettledRecord =
  | { id: string; kind: "completed"; summary: string }
  | { dismissKey: string; id: string; kind: "dismissed"; summary: string };

/**
 * Stable identity for local dismissal tracking: a routine item's server key
 * (`sourceId` + `sourceUrl`) survives briefing refreshes where positional row
 * IDs (`item-1`, `item-2`) get reassigned to newer items.
 */
function dismissKeyFor(item: HomeReviewItem): string {
  return item.dismissSource
    ? `${item.dismissSource.sourceId}\0${item.dismissSource.sourceUrl}`
    : item.id;
}

/**
 * A dismiss waits this long before it is sent (`recommendations.dismiss`
 * drops the item from the briefing for good), so Undo can keep it.
 */
export const DISMISS_UNDO_WINDOW_MS = 6000;
/** A note with nothing to undo stays this long. */
const SETTLED_NOTICE_MS = 4000;

function DeckItemGlyph({ item }: { item: HomeReviewItem }) {
  if (item.body.kind === "automation_proposal") {
    return (
      <span aria-hidden className="comma-fp-card-glyph comma-review-glyph-automation">
        <CalendarRepeatIcon />
      </span>
    );
  }
  if (item.kind === "task" && !item.source) {
    return (
      <span aria-hidden className="comma-fp-card-glyph comma-review-glyph-task">
        <BubbleAlertIcon />
      </span>
    );
  }
  return (
    <span aria-hidden className="comma-fp-card-glyph">
      <LinkProviderIcon source={item.source} />
    </span>
  );
}

/** When a card last changed ("6h ago", "yesterday", "Dec 2"), its full time on hover. */
function DeckItemTime({ at, locale }: { at: number; locale: CommaLocale }) {
  const ms = normalizeTimestamp(at);
  return (
    <time
      className="comma-fp-card-time"
      dateTime={new Date(ms).toISOString()}
      title={formatDate(ms, locale, { dateStyle: "medium", timeStyle: "short" })}
    >
      {formatRelativeDate(ms, locale, uiClock.now())}
    </time>
  );
}

/** What a side card of the reel says under its title: the reading, or the words it comes from. */
function peerSummary(item: HomeReviewItem): string | undefined {
  if (item.brief?.understanding) return item.brief.understanding;
  if (item.body.kind === "task_action") {
    return (
      item.body.summary ||
      quoteLinesToCleanText(item.body.quote, item.title) ||
      undefined
    );
  }
  if (item.body.kind === "draft_reply") return item.body.draft.contextExcerpt;
  return undefined;
}

/** The reader's words for Router Chat, with what the card is about. */
function askAboutCard(item: HomeReviewItem, text: string, isZh: boolean): string {
  const where = item.sourceUrl ? ` ${item.sourceUrl}` : "";
  return isZh
    ? `${text}\n\n（关于待拍板「${item.title}」${where}）`
    : `${text}\n\n(About “${item.title}”${where})`;
}

/**
 * A line at a card's foot to tell Comma something about it, as a story's
 * reply field does: Enter sends it to Router Chat and the card stays.
 * While idle, the send button stays hidden so the footer carries only one
 * primary action; focusing or typing expands the pill and reveals ↑.
 */
function HomeCardAsk({
  alwaysShowSend = false,
  focused,
  itemId,
  onFocusChange,
  onSend,
  onTextChange,
  placeholder,
  sendLabel,
  sentLabel,
  text,
}: {
  alwaysShowSend?: boolean;
  focused: boolean;
  itemId: string;
  onFocusChange: (itemId: string, focused: boolean) => void;
  onSend: (text: string) => void;
  onTextChange: (itemId: string, text: string) => void;
  placeholder: string;
  sendLabel: string;
  sentLabel: string;
  text: string;
}) {
  const [sent, setSent] = useState(false);
  const words = text.trim();
  const active = focused || words.length > 0;
  useEffect(() => {
    return () => {
      onFocusChange(itemId, false);
    };
  }, [itemId, onFocusChange]);
  return (
    <form
      className="comma-fp-card-ask"
      data-active={active ? "true" : undefined}
      onSubmit={(event) => {
        event.preventDefault();
        if (!words) return;
        onSend(words);
        onTextChange(itemId, "");
        setSent(true);
      }}
    >
      <input
        aria-label={placeholder}
        className="comma-fp-card-ask-field"
        data-testid={`fp-ask-${itemId}`}
        onBlur={() => onFocusChange(itemId, false)}
        onChange={(event) => {
          onTextChange(itemId, event.target.value);
          setSent(false);
        }}
        onFocus={() => onFocusChange(itemId, true)}
        onKeyDown={(event) => {
          if (event.key === "Escape") {
            event.stopPropagation();
            event.currentTarget.blur();
          }
        }}
        placeholder={sent ? sentLabel : placeholder}
        value={text}
      />
      {alwaysShowSend || active ? (
        <button
          aria-label={sendLabel}
          className="comma-fp-card-ask-send"
          data-testid={`fp-ask-send-${itemId}`}
          disabled={!words}
          onMouseDown={(event) => event.preventDefault()}
          type="submit"
        >
          <ArrowUpIcon aria-hidden />
        </button>
      ) : null}
    </form>
  );
}

/** A source's everyday name for a header: `Microsoft Outlook` reads `Outlook`. */
function shortSourceName(name: string): string {
  return name.replace(/^Microsoft\s+(?=\S)/, "");
}

function authorInitial(author: string): string {
  const trimmed = author.trim().replace(/^@+/, "");
  const match = trimmed.match(/[\p{L}\p{N}]/u);
  return (match ? match[0] : trimmed.charAt(0)).toUpperCase();
}

function OriginAvatar({
  author,
  authorAvatarRef,
  compact,
}: {
  author: string;
  authorAvatarRef?: string | undefined;
  compact?: boolean | undefined;
}) {
  const avatarUrl = useAvatarUrl(
    authorAvatarRef
      ? { source: "link-preview-avatar", ref: authorAvatarRef }
      : undefined
  );
  const [failedUrl, setFailedUrl] = useState<string>();
  const showAvatarImg = Boolean(avatarUrl && failedUrl !== avatarUrl);
  return (
    <span
      aria-hidden
      className={
        compact
          ? "comma-fp-origin-avatar comma-fp-origin-avatar-compact"
          : "comma-fp-origin-avatar"
      }
      data-has-image={showAvatarImg ? "true" : undefined}
    >
      {showAvatarImg ? (
        <img
          alt=""
          className="comma-fp-origin-avatar-img"
          onError={() => setFailedUrl(avatarUrl)}
          src={avatarUrl}
        />
      ) : (
        authorInitial(author)
      )}
    </span>
  );
}

function OriginMeta({
  author,
  authorAvatarRef,
  relationship,
  relationshipTone,
  testId,
  time,
}: {
  author?: string | undefined;
  authorAvatarRef?: string | undefined;
  relationship?: string | undefined;
  relationshipTone?: OriginRelationshipTone | undefined;
  testId: string;
  time?: string | undefined;
}) {
  if (!author && !relationship && !time) return null;
  return (
    <div className="comma-fp-origin-meta" data-testid={testId}>
      {author ? (
        <span className="comma-fp-origin-author">
          <OriginAvatar author={author} authorAvatarRef={authorAvatarRef} />
          <span className="comma-fp-origin-name" title={author}>
            {author}
          </span>
        </span>
      ) : null}
      {relationship ? (
        <span className="comma-fp-origin-rel" data-tone={relationshipTone ?? "muted"}>
          {relationship}
        </span>
      ) : null}
      {time ? <span className="comma-fp-origin-time">{time}</span> : null}
    </div>
  );
}

function formatOriginTime(
  timestampMs: number | undefined,
  locale: string
): string | undefined {
  if (timestampMs === undefined || !Number.isFinite(timestampMs)) return undefined;
  const now = new Date(uiClock.now());
  const date = new Date(timestampMs);
  if (Number.isNaN(date.getTime())) return undefined;
  const sameYear = date.getFullYear() === now.getFullYear();
  const sameDay =
    sameYear && date.getMonth() === now.getMonth() && date.getDate() === now.getDate();
  try {
    if (sameDay) {
      return new Intl.DateTimeFormat(locale, {
        hour: "2-digit",
        minute: "2-digit",
        hour12: false,
      }).format(date);
    }
    return new Intl.DateTimeFormat(locale, {
      ...(sameYear ? {} : { year: "numeric" }),
      month: "short",
      day: "numeric",
    }).format(date);
  } catch {
    return undefined;
  }
}

function quoteLinesToCleanText(
  lines: readonly { runs: readonly { text: string }[] }[] | undefined,
  title: string
): string {
  if (!lines || lines.length === 0) return "";
  const joined = lines
    .map((line) => line.runs.map((run) => run.text).join(""))
    .join("\n");
  return cleanRecommendationText(joined, title);
}

function isInteractiveCardTarget(target: EventTarget | null): boolean {
  if (!(target instanceof Element)) return false;
  return Boolean(
    target.closest(
      'button, a, input, textarea, select, [role="button"], [role="menuitem"], [contenteditable="true"], .comma-fp-card-footer'
    )
  );
}

/** Where Left and Right move a caret, a slider or a menu's focus. */
function isTextEntryTarget(target: EventTarget | null): boolean {
  if (!(target instanceof Element)) return false;
  return Boolean(
    target.closest(
      'input, textarea, select, [contenteditable="true"], [role="menu"], [role="menuitem"], [role="slider"], [role="textbox"]'
    )
  );
}

function resolveExternalHttpUrl(raw: string | undefined): string | null {
  if (!raw) return null;
  try {
    const parsed = new URL(raw);
    if (parsed.protocol !== "http:" && parsed.protocol !== "https:") return null;
    return parsed.toString();
  } catch {
    return null;
  }
}

/** Marks a node live two frames after it mounts, so `@starting-style`
 * entrances gated on `[data-live]` play for things the user causes later,
 * never for the first paint (mount, refetch, returning to a view). */
function markLiveAfterMount(node: HTMLElement) {
  uiClock.frame(() => {
    uiClock.frame(() => {
      node.dataset.live = "true";
    });
  });
}

/** Home's trailing rail: the open Router thread rides it. */
const THREAD_RAIL = "tasks";
const THREAD_PANEL_ID = "comma-home-thread-panel";

/** Router Chat inside the desk has no rails of its own: both fold away, so its
 * HomeLayout neither holds the chat's width nor animates a track. */
const routerChatRailState: CommaHomeRailState = {
  collapsed: commaHomeRailFoldsOpen,
  folds: { greet: true, tasks: true },
  toggleCollapsed: () => {},
};

/**
 * First-Principles Home (Sidebar + Router Chat + Decision Deck Window):
 *
 * - Sidebar: Greeting + Daily Reminders (meetings, running tasks, connected apps).
 * - Canvas (`comma-home-chat`): Always-on Proactive Router Chat, an open Router
 *   thread beside it.
 * - Decision Deck ("To decide"): Modal window opened from the greeting
 *   subtitle button or card anchors.
 */
export const HomeDesk = memo(function HomeDesk({
  briefing,
  calendarConnected = false,
  collaborations,
  currentUserId,
  greetingName,
  items,
  onCloseCollaboration,
  onConnectApps,
  onDiscuss,
  onDismiss,
  onExecute,
  onLeaveCollaboration,
  onOpenCollaboration,
  onOpenTaskPage,
  onOpenTasks,
  onOpenSource,
  onOpenUrl,
  onPreviewTask,
  onAskRouter,
  onOpenWidget,
  onRefreshBriefing,
  people,
  peopleEnabled = false,
  stagedPromptTexts,
  isRefreshingBriefing = false,
  refreshBriefingDisabled = false,
  renderRouterChat,
  renderTaskPreview,
  surfaceActive = true,
  tasks,
  upcomingMeetings,
  upcomingMeetingsError = false,
  upcomingMeetingsLoading = false,
  workspaceId,
}: HomeDeskProps) {
  const messages = useCommaMessages();
  const locale = useCommaLocale();
  const onboardingOpen = useOnboardingOpen();
  const isZh =
    locale.toLowerCase().startsWith("zh") ||
    /[\u4e00-\u9fff]/.test(messages.tasks_all());

  const feedRef = useRef<HTMLDivElement | null>(null);
  const deskRef = useRef<HTMLDivElement | null>(null);
  /** The deck window's content while it is open: a link menu opened from a
   * card anchors there, inside the dialog, so the dialog keeps it as its own. */
  const deckViewRef = useRef<HTMLDivElement | null>(null);
  const linkMenuAnchorRef = useRef<HTMLDivElement | null>(null);
  const linkMenuTargetRef = useRef<{
    openInComma?: (() => void) | undefined;
    url: string;
  } | null>(null);
  const [linkMenuCanOpenInComma, setLinkMenuCanOpenInComma] = useState(false);
  const {
    isOpen: isLinkMenuOpen,
    pointerOffsets: linkMenuPointerOffsets,
    handleOpenChange: setLinkMenuOpen,
    openAtPointer: openLinkMenuAtPointer,
  } = useTextEditContextMenuState({
    isEnabled: true,
    preserveTextSelection: true,
  });
  const [deckOpen, setDeckOpen] = useState(false);
  // The left side has no room beside the chat: until it closes, the deck is a window.
  const [deckInWindow, setDeckInWindow] = useState(false);
  const decidesHere = deckOpen && !deckInWindow;
  const deckCollapsed = !deckOpen;

  const [completedMap, setCompletedMap] = useState<Record<string, string>>({});
  const [lastCompleted, setLastCompleted] = useState<SettledRecord | null>(null);
  const [dismissedIds, setDismissedIds] = useState<ReadonlySet<string>>(
    () => new Set()
  );
  const [editedDrafts, setEditedDrafts] = useState<Record<string, string>>({});
  const [askTextByCard, setAskTextByCard] = useState<Record<string, string>>({});
  const [focusedAskCardId, setFocusedAskCardId] = useState<string | null>(null);
  const handleAskTextChange = useCallback((itemId: string, nextText: string) => {
    setAskTextByCard((current) => {
      if (nextText === "") {
        if (!(itemId in current)) return current;
        const next = { ...current };
        delete next[itemId];
        return next;
      }
      return current[itemId] === nextText
        ? current
        : { ...current, [itemId]: nextText };
    });
  }, []);
  const handleAskFocusChange = useCallback((itemId: string, isFocused: boolean) => {
    setFocusedAskCardId((current) =>
      isFocused ? itemId : current === itemId ? null : current
    );
  }, []);
  const [selectedOptionByCard, setSelectedOptionByCard] = useState<
    Record<string, number>
  >({});
  const [expandedTextIds, setExpandedTextIds] = useState<ReadonlySet<string>>(
    () => new Set()
  );
  const [activeId, setActiveId] = useState<string | undefined>(items[0]?.id);
  // What each card's chat button staged, by card: several cards may be
  // staged at once.
  const [stagedByCard, setStagedByCard] = useState<Readonly<Record<string, string>>>(
    {}
  );
  const [stagedContext, setStagedContext] = useState<StagedRouterContext | undefined>(
    undefined
  );
  const [busyIds, setBusyIds] = useState<ReadonlySet<string>>(() => new Set());
  const [flash, setFlash] = useState<{ id: string; turn: number }>();
  /** How the next top card arrives, set by the action that replaces it. */
  const pendingEnterRef = useRef<DeckCardEnter | undefined>(undefined);
  const settledNoteRef = useLeavingNote<HTMLDivElement>();

  const setDeskNode = useCallback((node: HTMLDivElement | null) => {
    deskRef.current = node;
    if (node) markLiveAfterMount(node);
  }, []);

  // The deck opens in the left side: one the reader folded away comes back.
  const openDeck = useCallback(() => {
    setSidebarFolded("home", false);
    setDeckInWindow(false);
    setDeckOpen(true);
  }, []);

  useEffect(() => subscribeHomeDeckOpen(openDeck), [openDeck]);
  const greetLabel = messages.home_greet_panel();
  useEffect(() => {
    if (!surfaceActive || !decidesHere) return undefined;
    let seen = false;
    const look = () => {
      const sidebar = readShownSidebar();
      if (sidebar?.label !== greetLabel) return;
      if (sidebar.shown) seen = true;
      // The left side went away with the deck in it: folded, or for want of room.
      else if (seen) setDeckOpen(false);
      else setDeckInWindow(true);
    };
    look();
    return subscribeShownSidebar(look);
  }, [decidesHere, greetLabel, surfaceActive]);

  const closeDeck = useCallback(() => setDeckOpen(false), []);
  /** What a card opens stands beside the left side: only the window is in its way. */
  const clearTheWay = useCallback(() => {
    if (deckInWindow) setDeckOpen(false);
  }, [deckInWindow]);

  const toggleDeck = useCallback(() => {
    if (deckOpen) closeDeck();
    else openDeck();
  }, [closeDeck, deckOpen, openDeck]);

  const waitingItems = useMemo(
    () =>
      items.filter(
        (item) => !completedMap[item.id] && !dismissedIds.has(dismissKeyFor(item))
      ),
    [completedMap, dismissedIds, items]
  );
  const deckItems = useSteadyOrder(waitingItems, deckOpen, activeId);

  // The reader cleared the last card just now (not a deck that opened
  // empty, nor a briefing whose snapshot was revoked to null): the cleared
  // note celebrates once.
  const [justCleared, setJustCleared] = useState(false);
  const shownCountRef = useRef(deckItems.length);
  const revokedToNoBriefing =
    items.length === 0 && Boolean(briefing && !briefing.envelope?.snapshot);
  useLayoutEffect(() => {
    const before = shownCountRef.current;
    shownCountRef.current = deckItems.length;
    if (deckItems.length > 0 || revokedToNoBriefing) setJustCleared(false);
    else if (before > 0) setJustCleared(true);
  }, [deckItems.length, revokedToNoBriefing]);

  const activeItem = useMemo(() => {
    if (deckItems.length === 0) return undefined;
    return deckItems.find((item) => item.id === activeId) ?? deckItems[0];
  }, [activeId, deckItems]);

  const activeIndex = activeItem ? deckItems.indexOf(activeItem) : -1;

  // A card anchor in Router Chat (or a reminder row) opens the deck window on
  // that card, which washes once so the eye lands on it.
  const focusItem = useCallback(
    (id: string) => {
      openDeck();
      setActiveId(id);
      setFlash((current) => ({ id, turn: (current?.turn ?? 0) + 1 }));
    },
    [openDeck]
  );

  /** Shows the card `direction` places away (1: next, -1: previous), if any. */
  const goToCard = useCallback(
    (direction: -1 | 1) => {
      const target = deckItems[activeIndex + direction];
      if (!activeItem || !target) return;
      playDeckCardExit(feedRef.current, activeItem.id, direction > 0 ? "next" : "prev");
      holdDeckGlance(feedRef.current, direction, false);
      pendingEnterRef.current = direction > 0 ? "next" : "prev";
      setFlash(undefined);
      setActiveId(target.id);
    },
    [activeIndex, activeItem, deckItems]
  );

  const getActiveBriefOption = useCallback(
    (
      item: HomeReviewItem
    ): { index: number; option: RecommendationBriefOption } | undefined => {
      if (!item.brief || item.brief.options.length === 0) return undefined;
      const rawIndex = selectedOptionByCard[item.id] ?? 0;
      const index =
        rawIndex >= 0 && rawIndex < item.brief.options.length ? rawIndex : 0;
      const option = item.brief.options[index];
      return option ? { index, option } : undefined;
    },
    [selectedOptionByCard]
  );

  const getDraftKey = useCallback(
    (item: HomeReviewItem): string => {
      const active = getActiveBriefOption(item);
      return active ? `${item.id}::opt:${active.index}` : item.id;
    },
    [getActiveBriefOption]
  );

  const getDraftValue = useCallback(
    (item: HomeReviewItem): string | undefined => {
      const draftKey = getDraftKey(item);
      if (draftKey in editedDrafts) return editedDrafts[draftKey];
      const active = getActiveBriefOption(item);
      if (active) return active.option.draft;
      if (item.body.kind === "draft_reply") return item.body.draft.body;
      if (item.body.kind === "field_diff") return item.body.diff.commentDraft;
      return undefined;
    },
    [editedDrafts, getActiveBriefOption, getDraftKey]
  );

  const doneSummaryFor = useCallback(
    (item: HomeReviewItem): string => {
      switch (item.primaryAction.kind) {
        case "send_reply":
          return messages.home_review_done_sent({ title: item.title });
        case "apply_changes":
          return messages.home_review_done_applied({ title: item.title });
        case "create_automation":
          return messages.home_review_done_created({ title: item.title });
        case "approve_task":
          return messages.home_review_done_approved({ title: item.title });
        // Sent to Router Chat as a request: Comma carries it out (a draft
        // saved, a Task started), so the note says who has it now.
        case "start_task":
          return messages.home_review_done_handed({ title: item.title });
        case "open_url":
          return messages.home_review_done_started({ title: item.title });
      }
    },
    [messages]
  );

  const advanceAfterRemoving = useCallback(
    (removedId: string) => {
      const remaining = deckItems.filter((item) => item.id !== removedId);
      const removedIndex = deckItems.findIndex((item) => item.id === removedId);
      // The row closes the gap: the card after it moves into its place from
      // the right; past the end, the one before it, from the left.
      const after = remaining[removedIndex];
      const next = after ?? remaining[removedIndex - 1];
      if (next) {
        holdDeckGlance(feedRef.current, after ? 1 : -1, true);
        pendingEnterRef.current = after ? "fill-next" : "fill-prev";
      }
      setActiveId(next?.id);
    },
    [deckItems]
  );

  // The settled note goes away by itself: a dismiss's once it is sent, any
  // other once read. One timer, for the note on show.
  const noticeTimerRef = useRef<CancelUiTimer | undefined>(undefined);
  const showSettled = useCallback((record: SettledRecord | null, ms?: number) => {
    noticeTimerRef.current?.();
    noticeTimerRef.current = undefined;
    setLastCompleted(record);
    if (record && ms !== undefined) {
      noticeTimerRef.current = uiClock.after(ms, () => {
        noticeTimerRef.current = undefined;
        setLastCompleted((current) => (current?.id === record.id ? null : current));
      });
    }
  }, []);

  // Dismisses not sent yet, by item: each sends on its own when its window
  // ends, so a second dismiss neither sends nor drops the first. Each keeps
  // the dismiss it was made with: it goes to the workspace it was made in.
  const pendingDismissRef = useRef(
    new Map<
      string,
      {
        cancel: CancelUiTimer;
        dismiss: HomeDeskProps["onDismiss"];
        item: HomeReviewItem;
      }
    >()
  );
  const onDismissRef = useRef(onDismiss);
  onDismissRef.current = onDismiss;
  const sendDismiss = useCallback(
    (dismissKey: string): Promise<void> => {
      const pending = pendingDismissRef.current.get(dismissKey);
      if (!pending) return Promise.resolve();
      pendingDismissRef.current.delete(dismissKey);
      pending.cancel();
      const sent = pending.dismiss?.(pending.item);
      return Promise.resolve(sent).then((ok) => {
        // The server kept it: the card comes back.
        if (ok !== false) {
          handleAskTextChange(pending.item.id, "");
          handleAskFocusChange(pending.item.id, false);
          return;
        }
        setDismissedIds((prev) => {
          if (!prev.has(dismissKey)) return prev;
          const next = new Set(prev);
          next.delete(dismissKey);
          return next;
        });
      });
    },
    [handleAskFocusChange, handleAskTextChange]
  );
  const flushPendingDismisses = useCallback((): Promise<void> => {
    const keys = [...pendingDismissRef.current.keys()];
    if (keys.length === 0) return Promise.resolve();
    noticeTimerRef.current?.();
    noticeTimerRef.current = undefined;
    setLastCompleted((current) => (current?.kind === "dismissed" ? null : current));
    return Promise.all(keys.map((key) => sendDismiss(key))).then(() => undefined);
  }, [sendDismiss]);
  // Leaving Home or reloading/closing the window sends what is waiting: the reader meant it.
  useEffect(() => {
    const pending = pendingDismissRef.current;
    const flushSync = () => {
      for (const key of pending.keys()) void sendDismiss(key);
    };
    if (typeof window !== "undefined") {
      window.addEventListener("pagehide", flushSync);
      window.addEventListener("beforeunload", flushSync);
    }
    return () => {
      if (typeof window !== "undefined") {
        window.removeEventListener("pagehide", flushSync);
        window.removeEventListener("beforeunload", flushSync);
      }
      noticeTimerRef.current?.();
      flushSync();
    };
  }, [sendDismiss]);
  const [flushingRefresh, setFlushingRefresh] = useState(false);
  const handleRefreshBriefing = useCallback(async () => {
    if (!onRefreshBriefing || flushingRefresh) return;
    if (pendingDismissRef.current.size === 0) {
      onRefreshBriefing();
      return;
    }
    setFlushingRefresh(true);
    try {
      await flushPendingDismisses();
      onRefreshBriefing();
    } finally {
      setFlushingRefresh(false);
    }
  }, [flushPendingDismisses, flushingRefresh, onRefreshBriefing]);

  // What the reader settled here belongs to this workspace: another one (a
  // Team workspace after the personal one) starts the deck afresh. Dismisses
  // still waiting are sent, each to its own workspace. Router Chat beside the
  // deck stays mounted, so its draft and focus are untouched.
  const writesWidget =
    useWidgetFocus(homeLayoutKey(workspaceId, currentUserId ?? "")) !== undefined;
  const shownWorkspaceRef = useRef(workspaceId);
  useLayoutEffect(() => {
    const before = shownWorkspaceRef.current;
    shownWorkspaceRef.current = workspaceId;
    if (!before || before === workspaceId) return;
    for (const key of pendingDismissRef.current.keys()) void sendDismiss(key);
    noticeTimerRef.current?.();
    noticeTimerRef.current = undefined;
    setCompletedMap({});
    setLastCompleted(null);
    setDismissedIds(new Set());
    setEditedDrafts({});
    setAskTextByCard({});
    setFocusedAskCardId(null);
    setSelectedOptionByCard({});
    setExpandedTextIds(new Set());
    setStagedContext(undefined);
    setStagedByCard({});
    setJustCleared(false);
    setActiveId(undefined);
  }, [sendDismiss, workspaceId]);

  const handleExecute = useCallback(
    async (item: HomeReviewItem) => {
      if (busyIds.has(item.id)) return;
      setBusyIds((prev) => new Set([...prev, item.id]));
      try {
        const activeOption = getActiveBriefOption(item)?.option;
        if (activeOption) {
          await onExecute(item, getDraftValue(item), activeOption);
        } else {
          await onExecute(item, getDraftValue(item));
        }
        playDeckCardExit(feedRef.current, item.id, "execute");
        const summary = doneSummaryFor(item);
        setCompletedMap((prev) => ({ ...prev, [item.id]: summary }));
        // Approved, sent or started: done on the server, nothing to undo.
        showSettled({ id: item.id, kind: "completed", summary }, SETTLED_NOTICE_MS);
        advanceAfterRemoving(item.id);
      } finally {
        setBusyIds((prev) => {
          const next = new Set(prev);
          next.delete(item.id);
          return next;
        });
      }
    },
    [
      advanceAfterRemoving,
      busyIds,
      doneSummaryFor,
      getActiveBriefOption,
      getDraftValue,
      onExecute,
      showSettled,
    ]
  );

  const handleUndoSettled = useCallback(
    (record: SettledRecord) => {
      if (record.kind === "completed") return;
      const pending = pendingDismissRef.current.get(record.dismissKey);
      // Sent already: the briefing no longer has it, so there is no Undo.
      if (!pending) return;
      pending.cancel();
      pendingDismissRef.current.delete(record.dismissKey);
      setDismissedIds((prev) => {
        const next = new Set(prev);
        next.delete(record.dismissKey);
        return next;
      });
      showSettled(null);
      // The card on screen steps aside to its place beside the one coming
      // back, as on a step, while that one drops back in where it was lifted.
      if (activeItem && activeItem.id !== record.id) {
        const back = items.findIndex((item) => item.id === record.id);
        const here = items.findIndex((item) => item.id === activeItem.id);
        playDeckCardExit(feedRef.current, activeItem.id, back < here ? "prev" : "next");
      }
      pendingEnterRef.current = "return";
      setActiveId(record.id);
    },
    [activeItem, items, showSettled]
  );

  const handleDismiss = useCallback(
    (item: HomeReviewItem) => {
      const dismissKey = dismissKeyFor(item);
      playDeckCardExit(feedRef.current, item.id, "dismiss");
      setDismissedIds((prev) => new Set([...prev, dismissKey]));
      advanceAfterRemoving(item.id);
      // Held for the Undo window, then sent; Undo inside it sends nothing.
      pendingDismissRef.current.get(dismissKey)?.cancel();
      pendingDismissRef.current.set(dismissKey, {
        item,
        dismiss: onDismissRef.current,
        cancel: uiClock.after(DISMISS_UNDO_WINDOW_MS, () => {
          void sendDismiss(dismissKey);
        }),
      });
      showSettled(
        {
          dismissKey,
          id: item.id,
          kind: "dismissed",
          summary: messages.home_review_marked_done({ title: item.title }),
        },
        DISMISS_UNDO_WINDOW_MS
      );
    },
    [advanceAfterRemoving, messages, sendDismiss, showSettled]
  );

  const handleDiscussInRouter = useCallback(
    (item: HomeReviewItem) => {
      const activeOption = getActiveBriefOption(item)?.option;
      const draftText = getDraftValue(item);
      const text = item.brief
        ? buildReviewExecutePrompt(item, {
            editedText: draftText,
            isZh,
            selectedOption: activeOption,
          })
        : (draftText ?? item.discussPrompt);
      // What the composer receives (RouteScreens' handleDiscuss): the text as
      // edited, trimmed, else the card's prompt.
      const staged = text.trim() || item.discussPrompt;
      setStagedByCard((current) => ({ ...current, [item.id]: staged }));
      setStagedContext({ id: item.id, label: item.title, text });
      setActiveId(item.id);
      clearTheWay();
      if (activeOption) {
        onDiscuss?.(item, draftText, activeOption);
      } else {
        onDiscuss?.(item, text);
      }
    },
    [clearTheWay, getActiveBriefOption, getDraftValue, isZh, onDiscuss]
  );

  // A decision card's Details open its Task beside Home, in the chat sidebar,
  // and the deck in the left side stays (Cmd/Ctrl-click: the Task's own page).
  const handleOpenItemTask = useCallback(
    (item: HomeReviewItem, event?: MouseEvent) => {
      const task = item.task;
      if (!task) return;
      clearTheWay();
      if ((event?.metaKey || event?.ctrlKey) && onOpenTaskPage) {
        onOpenTaskPage(task);
        return;
      }
      onOpenSource?.(item);
    },
    [clearTheWay, onOpenSource, onOpenTaskPage]
  );

  const handleOpenReference = useCallback(
    (item: HomeReviewItem, explicitUrl?: string) => {
      const targetUrl = explicitUrl ?? item.sourceUrl;
      clearTheWay();
      if (
        onOpenSource &&
        (item.task ||
          (item.sourceUrl && (!explicitUrl || explicitUrl === item.sourceUrl)))
      ) {
        onOpenSource(item);
        return;
      }
      if (targetUrl && onOpenUrl) {
        onOpenUrl(targetUrl);
      }
    },
    [clearTheWay, onOpenSource, onOpenUrl]
  );

  const handleLinkMenuOpenChange = useCallback(
    (open: boolean) => {
      const changed = setLinkMenuOpen(open);
      if (!open && changed) {
        linkMenuTargetRef.current = null;
      }
    },
    [setLinkMenuOpen]
  );

  useEffect(() => {
    if (!isLinkMenuOpen) return;
    const close = () => handleLinkMenuOpenChange(false);
    window.addEventListener("blur", close);
    return () => window.removeEventListener("blur", close);
  }, [handleLinkMenuOpenChange, isLinkMenuOpen]);

  const openLinkMenu = useCallback(
    (
      event: MouseEvent<HTMLElement>,
      rawUrl: string | undefined,
      openInComma?: (() => void) | undefined
    ) => {
      const url = resolveExternalHttpUrl(rawUrl);
      const anchor = deckViewRef.current ?? deskRef.current;
      if (!url || !anchor) return;
      event.preventDefault();
      event.stopPropagation();
      linkMenuTargetRef.current = { openInComma, url };
      linkMenuAnchorRef.current = anchor;
      setLinkMenuCanOpenInComma(Boolean(openInComma));
      openLinkMenuAtPointer(
        anchor,
        event.clientX,
        event.clientY,
        event.target instanceof Element ? event.target : event.currentTarget
      );
    },
    [openLinkMenuAtPointer]
  );

  const handleLinkMenuAction = useCallback(
    (action: LinkContextMenuAction) => {
      const target = linkMenuTargetRef.current;
      if (!target) return;
      if (action === "open-external-browser") {
        void openUrlInExternalBrowser(target.url);
        return;
      }
      if (action === "open-in-comma") {
        target.openInComma?.();
        return;
      }
      if (action === "copy-link") {
        void copyWithFeedback(() => copyTextToClipboard(target.url), messages);
      }
    },
    [messages]
  );

  const handleDailyLinkContextMenu = useCallback(
    (
      event: MouseEvent<HTMLElement>,
      url: string,
      options?: { sourceId?: string | undefined }
    ) => {
      openLinkMenu(event, url, onOpenUrl ? () => onOpenUrl(url, options) : undefined);
    },
    [onOpenUrl, openLinkMenu]
  );

  const linkMenuDisabledActions = useMemo(
    () => ({ openInComma: !linkMenuCanOpenInComma }),
    [linkMenuCanOpenInComma]
  );

  const linkMenuLabels = useMemo(
    () => ({
      ariaLabel: messages.chat_link_menu(),
      copyLink: messages.chat_copy_link(),
      openInComma: messages.chat_open_in_comma(),
      openInExternalBrowser: messages.chat_open_in_external_browser(),
    }),
    [messages]
  );

  const hasDeckContent = deckItems.length > 0 || Boolean(lastCompleted);
  const isClearedRail = deckOpen && deckItems.length === 0;
  const deckMode = !deckOpen ? "collapsed" : isClearedRail ? "cleared" : "active";

  // An open Router thread stands beside the chat, and the page's sidebar gives way to it. Where the route cannot hold
  // it beside the chat's floor, it slides over the chat instead (HomeThreadDrawer).
  const threadHost = useRouterThreadHost();
  const threads = threadHost?.kind === "home";
  const threadOpen = threads && threadHost.request !== undefined;
  const threadOverChat = useHomeThreadOverChat(surfaceActive, deskRef);
  const threadDocked = threadOpen && !threadOverChat;
  const threadDrawn = threadOpen && threadOverChat;
  // The width the reader dragged the thread to, on this device: the rail and the drawer share it.
  const [threadWidth, setThreadWidth] = useState(readHomeThreadWidth);
  const changeThreadWidth = useCallback((width: number) => {
    setThreadWidth(width);
    saveHomeThreadWidth(width);
  }, []);
  const deskRailState = useMemo<CommaHomeRailState>(
    () => ({
      // Closing the thread is a reader's collapse, not a fold the width forced. The chat widens with it as it
      // slides out, as it narrowed when it slid in.
      chatFollows: { tasks: true },
      collapsed: { greet: false, tasks: !threadOpen },
      // The greeting is the page's sidebar (RouteSplit), so the layout keeps no rail for it.
      folds: { greet: true, tasks: !threads || threadOverChat },
      toggleCollapsed: () => {},
      widths: { greet: 0, tasks: threads ? threadWidth : 0 },
    }),
    [threadOpen, threadOverChat, threadWidth, threads]
  );
  // The thread mounts where it shows: in the rail beside the chat, or in the drawer over it.
  const [threadDock, setThreadDock] = useState<HTMLElement | null>(null);
  const [threadDrawer, setThreadDrawer] = useState<HTMLElement | null>(null);
  const setThreadSlot = threadHost?.setSlot;
  const threadSlotIsDrawer = useHomeThreadInDrawer(threadOpen, threadOverChat);
  useLayoutEffect(() => {
    if (!setThreadSlot) return;
    setThreadSlot(threadSlotIsDrawer ? threadDrawer : threadDock);
  }, [setThreadSlot, threadDock, threadDrawer, threadSlotIsDrawer]);
  useLayoutEffect(
    () => (setThreadSlot ? () => setThreadSlot(null) : undefined),
    [setThreadSlot]
  );

  // The new top card rises from the stack, or drops back on top for an Undo,
  // only when an action here replaced it: a first paint, a refetch and
  // another workspace stay still.
  const activeCardId = activeItem?.id;
  const shownCardIdRef = useRef(activeCardId);
  useLayoutEffect(() => {
    const left = shownCardIdRef.current;
    shownCardIdRef.current = activeCardId;
    const enter = pendingEnterRef.current;
    pendingEnterRef.current = undefined;
    if (!enter || !activeCardId || !feedRef.current) return;
    const card = [
      ...feedRef.current.querySelectorAll<HTMLElement>("[data-fp-card-id]"),
    ].find((node) => node.dataset.fpCardId === activeCardId);
    if (!card) return;
    // The middle's box, before the card coming in starts from its side.
    const slot = card.getBoundingClientRect();
    playDeckCardEnter(card, enter);
    // The card it replaced is a side card again (a step, or an Undo): its
    // glance comes out of the middle with it.
    if (left && left !== activeCardId) playDeckGlanceArrive(card, left, slot);
  }, [activeCardId]);

  const deckSwipe = useDeckSwipe({
    canGo: (direction) => Boolean(deckItems[activeIndex + direction]),
    isInteractive: isInteractiveCardTarget,
    onCommit: goToCard,
  });

  // Left and right arrows switch cards, except where they move a caret or a
  // menu's focus.
  const handleDeckKeyDown = (event: KeyboardEvent<HTMLElement>) => {
    if (event.key !== "ArrowLeft" && event.key !== "ArrowRight") return;
    if (event.altKey || event.ctrlKey || event.metaKey || event.shiftKey) return;
    if (event.defaultPrevented || isTextEntryTarget(event.target)) return;
    event.preventDefault();
    goToCard(event.key === "ArrowRight" ? 1 : -1);
  };

  // One way out of the window, at the top right of whatever card is on the
  // stage (a decision, the later list, the empty note).
  const deckCloseButton = (
    <AriaButton
      aria-label={messages.common_close()}
      className="comma-fp-refresh-btn comma-fp-deck-close"
      data-testid="fp-deck-sheet-close"
      onPress={() => setDeckOpen(false)}
    >
      <XIcon aria-hidden />
    </AriaButton>
  );

  // The main action says what it does with the option chosen (reply in the
  // channel, save a draft, ask Comma): on the card and on the reel's rail.
  const primaryLabelFor = (item: HomeReviewItem) => {
    const option = getActiveBriefOption(item)?.option;
    return item.brief && option
      ? resolveBriefPrimaryLabel(item.brief, item.origin, item.sourceLabel, option, {
          askComma: messages.home_review_brief_ask_comma(),
          prepareReply: messages.home_review_brief_prepare_reply(),
          replyAsBot: messages.home_review_brief_reply_as_bot(),
          replyAsBotChannel: (channel) =>
            messages.home_review_brief_reply_as_bot_channel({ channel }),
          replyInChannel: (channel) =>
            messages.home_review_brief_reply_in_channel({ channel }),
          saveDraft: messages.home_review_brief_save_draft(),
          saveSourceDraft: (source) =>
            messages.home_review_brief_save_source_draft({ source }),
          sendReply: messages.home_review_brief_send_reply(),
        })
      : item.primaryAction.label;
  };

  // A suggestion's source, a drafted reply's original among them, sits in
  // its header where a Task card keeps its Details: a quiet link where it
  // opens, its name alone where it does not.
  const cardSourceOf = (item: HomeReviewItem) => {
    const canOpenSource = Boolean(
      (onOpenSource && (item.task || item.sourceUrl)) || (onOpenUrl && item.sourceUrl)
    );
    const sourceLink =
      item.body.kind === "draft_reply" ? item.body.draft.originalUrl : undefined;
    const canOpenHeaderSource = Boolean(canOpenSource || (sourceLink && onOpenUrl));
    const sourceName = item.sourceLabel || (isZh ? "来源" : "Source");
    return {
      canOpenHeaderSource,
      headerSourceChannel: item.origin?.channel,
      headerSourceShortName: shortSourceName(sourceName),
      showsSourceInHeader:
        !item.task && Boolean(canOpenHeaderSource || item.sourceLabel),
      sourceLink,
      sourceName,
    };
  };

  // A card beside the one in the middle of the reel, as the reel shows it:
  // the card's own top (where it comes from, its title, Comma's reading) in
  // the card's own markup and styles, so a card turning into its glance or
  // back only gains or loses what lies below; nothing in it moves. Inert,
  // and without the card's ids: the reel's side card is the one control.
  const renderDeckGlance = (item: HomeReviewItem) => {
    const source = cardSourceOf(item);
    const reading = peerSummary(item);
    const sourceText = (
      <>
        <span className="comma-fp-card-source-name">
          {source.headerSourceShortName}
        </span>
        {source.headerSourceChannel ? (
          <span className="comma-fp-card-source-channel">
            {source.headerSourceChannel}
          </span>
        ) : null}
      </>
    );
    return (
      <div
        aria-hidden
        className="comma-fp-feed-card"
        data-brief={item.brief ? "true" : undefined}
      >
        <div className="comma-fp-feed-card-head">
          <div className="comma-fp-card-provenance">
            <DeckItemGlyph item={item} />
            {item.task ? (
              <span className="comma-fp-card-source-label">
                <span className="comma-fp-card-source-name">
                  {messages.home_review_task_source()}
                </span>
              </span>
            ) : source.showsSourceInHeader && source.canOpenHeaderSource ? (
              <span className="comma-fp-card-source-btn">
                {sourceText}
                <ArrowUpRightIcon className="comma-fp-card-ref-arrow" />
              </span>
            ) : source.showsSourceInHeader && item.sourceLabel ? (
              <span className="comma-fp-card-source-label">{sourceText}</span>
            ) : null}
            {item.at ? <DeckItemTime at={item.at} locale={locale} /> : null}
          </div>
          <div className="comma-fp-feed-card-title">{item.title}</div>
        </div>
        {reading ? (
          <div className="comma-fp-card-scroll">
            <div className="comma-fp-feed-card-sections">
              <div className="comma-fp-card-block comma-fp-brief-context">
                <div className="comma-fp-brief-understanding">{reading}</div>
              </div>
            </div>
          </div>
        ) : null}
      </div>
    );
  };

  const renderFeedCard = (item: HomeReviewItem) => {
    const itemDraftValue = getDraftValue(item);
    const isBusy = busyIds.has(item.id);
    const isFocused = activeId === item.id;
    const {
      canOpenHeaderSource,
      headerSourceChannel,
      headerSourceShortName,
      showsSourceInHeader,
      sourceLink,
      sourceName,
    } = cardSourceOf(item);
    const headerSourceAccessibleName = headerSourceChannel
      ? `${sourceName} (${headerSourceChannel})`
      : sourceName;
    const originRelationLabel = formatOriginRelationship(item.origin?.relationship, {
      assigned: messages.home_review_rel_assigned(),
      awaitingReply: messages.home_review_rel_awaiting_reply(),
      checkFailed: messages.home_review_rel_check_failed(),
      dm: messages.home_review_rel_dm(),
      invited: messages.home_review_rel_invited(),
      junk: messages.home_review_rel_junk(),
      mentioned: messages.home_review_rel_mentioned(),
      reviewRequested: messages.home_review_rel_review_requested(),
      threadReply: messages.home_review_rel_thread_reply(),
    });
    const originRelationTone = originRelationshipTone(item.origin?.relationship);
    const originTimeLabel = formatOriginTime(item.origin?.occurredAt, locale);
    const draftOriginAuthor =
      item.body.kind === "draft_reply"
        ? (item.body.draft.contextSender ?? item.origin?.author)
        : undefined;
    const activeBriefChoice = getActiveBriefOption(item);
    const activeBriefOption = activeBriefChoice?.option;
    const activeBriefIndex = activeBriefChoice?.index ?? 0;
    const isBriefCard = Boolean(item.brief && activeBriefOption);
    const itemDraftKey = getDraftKey(item);
    const rawTaskProse =
      item.body.kind === "task_action"
        ? item.body.summary || quoteLinesToCleanText(item.body.quote, item.title)
        : "";
    const taskProse = stripDuplicateAuthorPrefix(rawTaskProse, item.origin?.author);
    const isLongTaskProse = taskProse.length > 260;
    const proposedText = activeBriefOption
      ? activeBriefOption.draft
      : item.body.kind === "draft_reply"
        ? item.body.draft.body
        : item.body.kind === "field_diff"
          ? item.body.diff.commentDraft
          : undefined;
    const isDraftEdited =
      proposedText !== undefined &&
      itemDraftKey in editedDrafts &&
      editedDrafts[itemDraftKey] !== proposedText;
    const primaryButtonLabel = primaryLabelFor(item);
    const primaryButton = (
      <AriaButton
        className="comma-fp-quiet-primary-btn"
        data-testid={`fp-primary-${item.id}`}
        isDisabled={isBusy}
        onPress={() => void handleExecute(item)}
      >
        {deckInWindow ? (
          primaryButtonLabel
        ) : (
          <span className="truncate">{primaryButtonLabel}</span>
        )}
      </AriaButton>
    );
    const isTaskProseExpanded = expandedTextIds.has(item.id);
    const itemTask = item.task;
    // Lit while what this card staged is still in the composer; without the
    // composer's texts, while it was the last card staged.
    const stagedText = stagedByCard[item.id];
    const markDoneLabel = messages.home_deck_action_done();
    const markDoneHint = isZh
      ? "先这样，从待拍板里拿掉"
      : "Leave it as it is, off the list";
    const isTaskCard = item.kind === "task";
    const isStaged = stagedPromptTexts
      ? stagedText !== undefined && stagedPromptTexts.has(stagedText)
      : stagedContext?.id === item.id;
    const canOpenCard = Boolean(
      itemTask || (showsSourceInHeader && canOpenHeaderSource)
    );
    const cardExternalUrl = !itemTask
      ? resolveExternalHttpUrl(sourceLink ?? item.sourceUrl)
      : null;
    const openCardInComma = canOpenHeaderSource
      ? () => handleOpenReference(item, sourceLink)
      : undefined;
    const handleCardClick = (event: MouseEvent<HTMLElement>) => {
      if (!canOpenCard || event.defaultPrevented) return;
      if (isInteractiveCardTarget(event.target)) return;
      const selected =
        typeof window !== "undefined" ? window.getSelection()?.toString().trim() : "";
      if (selected) return;
      if (itemTask) {
        handleOpenItemTask(item, event);
      } else {
        handleOpenReference(item, sourceLink);
      }
    };
    const handleCardContextMenu = (event: MouseEvent<HTMLElement>) => {
      if (event.defaultPrevented) return;
      const anchorUrl = resolveHttpLinkFromEventTarget(
        event.target,
        event.currentTarget
      );
      if (anchorUrl) {
        openLinkMenu(
          event,
          anchorUrl,
          onOpenUrl ? () => onOpenUrl(anchorUrl) : undefined
        );
        return;
      }
      if (!cardExternalUrl || isInteractiveCardTarget(event.target)) return;
      const selected =
        typeof window !== "undefined" ? window.getSelection()?.toString().trim() : "";
      if (selected) return;
      openLinkMenu(event, cardExternalUrl, openCardInComma);
    };

    const toggleTaskProse = () =>
      setExpandedTextIds((prev) => {
        const next = new Set(prev);
        if (next.has(item.id)) next.delete(item.id);
        else next.add(item.id);
        return next;
      });
    const headerSource = (
      <>
        <span className="comma-fp-card-source-name">{headerSourceShortName}</span>
        {headerSourceChannel ? (
          <span className="comma-fp-card-source-channel">{headerSourceChannel}</span>
        ) : null}
      </>
    );
    // What the main button asks for, before it is pressed: the reader decides on
    // the words, not on a label. The left side leaves out what the title says.
    const asksFor = !deckInWindow
      ? reviewPromptBeyondTitle(item)
      : itemTask || item.brief || item.body.kind !== "task_action"
        ? ""
        : buildReviewExecutePrompt(item, {
            editedText: itemDraftValue,
            isZh,
            selectedOption: activeBriefOption,
          });
    /** The window's card names its parts; in the left side only space sets them apart. */
    const windowLabel = (label: string) =>
      deckInWindow ? <span className="comma-fp-card-block-label">{label}</span> : null;
    // A card may be all in its title: the decision follows it at once.
    const hasBody =
      item.body.kind !== "task_action" ||
      Boolean(itemTask || isBriefCard || taskProse || asksFor);
    const reply = item.body.kind === "draft_reply" ? item.body.draft : undefined;
    const hasReplyContext = Boolean(
      reply &&
      (reply.recipient || reply.subject || reply.channelLabel || reply.contextExcerpt)
    );
    const sourceQuote =
      taskProse && item.body.kind === "task_action" ? (
        <>
          <blockquote
            className="comma-fp-quote"
            data-threaded={item.origin?.author ? "true" : undefined}
          >
            <HomeReviewProse
              clamped={isLongTaskProse && !isTaskProseExpanded}
              text={taskProse}
            />
          </blockquote>
          {isLongTaskProse ? (
            <button
              className="comma-fp-expand-prose-btn"
              onClick={toggleTaskProse}
              type="button"
            >
              {isTaskProseExpanded
                ? messages.home_review_show_less()
                : messages.home_review_show_more()}
            </button>
          ) : null}
        </>
      ) : null;

    // A Task is done by its main action; dismissing it would only
    // hide it until the next read.
    const leaveIt = isTaskCard ? null : (
      <Tooltip content={markDoneHint} placement="top">
        <AriaButton
          className={deckInWindow ? "comma-fp-deck-action" : "comma-fp-card-head-leave"}
          data-testid={`fp-dismiss-${item.id}`}
          onPress={() => handleDismiss(item)}
        >
          {deckInWindow ? <CheckLargeIcon aria-hidden /> : null}
          <span>{messages.home_deck_action_done()}</span>
        </AriaButton>
      </Tooltip>
    );
    const askText = askTextByCard[item.id] ?? "";
    const isAskFocused = focusedAskCardId === item.id;
    const isAskActive = !deckInWindow && (isAskFocused || askText.trim().length > 0);
    // Words for Comma about this card, sent from where it is read. A Task is
    // talked to in its own conversation (Details).
    const tellComma =
      onAskRouter && !isTaskCard ? (
        <HomeCardAsk
          alwaysShowSend={deckInWindow}
          focused={isAskFocused}
          itemId={item.id}
          onFocusChange={handleAskFocusChange}
          onSend={(text) => onAskRouter(askAboutCard(item, text, isZh))}
          onTextChange={handleAskTextChange}
          placeholder={isZh ? "对 Comma 说点什么…" : "Tell Comma…"}
          sentLabel={
            isZh
              ? "已发给 Comma，回复在首页对话里"
              : "Sent to Comma: its reply is in Home's chat"
          }
          sendLabel={isZh ? "发送" : "Send"}
          text={askText}
        />
      ) : null;
    // Without a Router to send to, the card's prompt is staged in the composer.
    const editInChat =
      onAskRouter || isTaskCard ? null : (
        <AriaButton
          className="comma-fp-deck-action"
          data-active={isStaged ? "true" : undefined}
          data-testid={`fp-discuss-${item.id}`}
          onPress={() => handleDiscussInRouter(item)}
        >
          <ChatBubbleIcon aria-hidden />
          <span>{messages.home_review_edit_in_chat()}</span>
        </AriaButton>
      );

    return (
      // oxlint-disable-next-line jsx-a11y/click-events-have-key-events, jsx-a11y/no-noninteractive-element-interactions -- clicking the card surface jumps to the same destination as its keyboard-focusable header button while preserving text selection.
      <article
        className="comma-fp-feed-card"
        data-brief={isBriefCard ? "true" : undefined}
        data-clickable={canOpenCard ? "true" : undefined}
        data-flash={flash?.id === item.id ? (flash.turn % 2 ? "a" : "b") : undefined}
        data-focused={isFocused ? "true" : undefined}
        data-fp-card-id={item.id}
        data-testid={`fp-card-${item.id}`}
        key={item.id}
        onAnimationEnd={(event) => {
          if (event.animationName.startsWith("comma-fp-card-flash")) {
            setFlash(undefined);
          }
        }}
        onClick={canOpenCard ? handleCardClick : undefined}
        onContextMenu={!itemTask ? handleCardContextMenu : undefined}
      >
        {/* Where it comes from, then what is to be decided: one quiet line
            of provenance over the page's one title. */}
        <header className="comma-fp-feed-card-head">
          <div className="comma-fp-card-provenance">
            <DeckItemGlyph item={item} />
            {itemTask ? (
              <span className="comma-fp-card-source-label">
                <span className="comma-fp-card-source-name">
                  {messages.home_review_task_source()}
                </span>
              </span>
            ) : showsSourceInHeader && canOpenHeaderSource ? (
              <button
                aria-label={
                  isZh
                    ? `在 ${headerSourceAccessibleName} 中打开`
                    : `Open in ${headerSourceAccessibleName}`
                }
                className="comma-fp-card-source-btn"
                data-testid={`fp-source-${item.id}`}
                onClick={() => handleOpenReference(item, sourceLink)}
                onContextMenu={
                  cardExternalUrl
                    ? (event) => openLinkMenu(event, cardExternalUrl, openCardInComma)
                    : undefined
                }
                title={
                  isZh
                    ? `在 ${headerSourceAccessibleName} 中打开`
                    : `Open in ${headerSourceAccessibleName}`
                }
                type="button"
              >
                {headerSource}
                <ArrowUpRightIcon aria-hidden className="comma-fp-card-ref-arrow" />
              </button>
            ) : showsSourceInHeader && item.sourceLabel ? (
              <span
                className="comma-fp-card-source-label"
                title={headerSourceAccessibleName}
              >
                {headerSource}
              </span>
            ) : null}
            {item.at ? <DeckItemTime at={item.at} locale={locale} /> : null}
          </div>
          {/* In the left side Leave it sits quietly at the header's end; in a
              window the page's close button owns that corner. */}
          {deckInWindow ? deckCloseButton : leaveIt}
          <h3 className="comma-fp-feed-card-title" title={item.title}>
            {item.title}
          </h3>
        </header>

        {/* Context, then what will be done: the page reads top to bottom and
            only this middle scrolls; the header and the decision stay put. */}
        {deckInWindow || hasBody ? (
          <ScrollArea
            className="comma-fp-card-scroll"
            edgeEffect="mask"
            orientation="vertical"
            scrollbarVisibility="scroll"
          >
            <div className="comma-fp-feed-card-sections">
              {item.brief && activeBriefOption ? (
                <>
                  <section className="comma-fp-card-block comma-fp-brief-context">
                    <p
                      className="comma-fp-brief-understanding"
                      data-testid={`fp-brief-understanding-${item.id}`}
                    >
                      {item.brief.understanding}
                    </p>
                    {/* The words it comes from, whole: the decision is made on them. */}
                    {taskProse ? (
                      <div className="comma-fp-brief-original-expanded">
                        {item.origin?.author || originTimeLabel ? (
                          <div className="comma-fp-brief-original-meta">
                            {item.origin?.author ? (
                              <span className="comma-fp-origin-author">
                                <OriginAvatar
                                  author={item.origin.author}
                                  authorAvatarRef={item.origin.authorAvatarRef}
                                />
                                <span className="comma-fp-brief-original-author">
                                  {item.origin.author}
                                </span>
                              </span>
                            ) : null}
                            {originTimeLabel ? (
                              <span className="comma-fp-brief-original-time">
                                {originTimeLabel}
                              </span>
                            ) : null}
                          </div>
                        ) : null}
                        <blockquote
                          className="comma-fp-quote comma-fp-brief-original-quote"
                          data-testid={`fp-original-quote-${item.id}`}
                          data-threaded={item.origin?.author ? "true" : undefined}
                        >
                          <HomeReviewProse text={taskProse} />
                        </blockquote>
                      </div>
                    ) : null}
                  </section>

                  {item.brief.options.length > 1 ||
                  activeBriefOption.draft !== undefined ||
                  activeBriefOption.label.trim().toLowerCase() !==
                    item.title.trim().toLowerCase() ? (
                    <section className="comma-fp-card-block comma-fp-brief-action">
                      {item.brief.options.length > 1 ? (
                        <div className="comma-fp-card-field">
                          {windowLabel(messages.home_review_brief_options_label())}
                          <div
                            aria-label={
                              deckInWindow
                                ? undefined
                                : messages.home_review_brief_options_label()
                            }
                            className="comma-fp-brief-options"
                            data-testid={`fp-brief-options-${item.id}`}
                            // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role -- buttons named together, not fields of a form.
                            role={deckInWindow ? undefined : "group"}
                          >
                            {item.brief.options.map((option, index) => {
                              const selected = index === activeBriefIndex;
                              return (
                                <button
                                  aria-pressed={selected}
                                  className="comma-fp-brief-option-chip"
                                  data-selected={selected ? "true" : undefined}
                                  data-testid={`fp-brief-option-${item.id}-${index}`}
                                  key={`${option.label}-${index}`}
                                  onClick={() =>
                                    setSelectedOptionByCard((current) => ({
                                      ...current,
                                      [item.id]: index,
                                    }))
                                  }
                                  type="button"
                                >
                                  <span
                                    aria-hidden
                                    className="comma-fp-brief-option-radio"
                                  />
                                  {option.label}
                                </button>
                              );
                            })}
                          </div>
                        </div>
                      ) : null}

                      {activeBriefOption.draft !== undefined ? (
                        <div className="comma-fp-card-field">
                          {windowLabel(
                            activeBriefOption.effect === "reply"
                              ? messages.home_review_brief_draft_label()
                              : messages.home_review_brief_plan_label()
                          )}
                          <HomeEditableDraft
                            label={
                              activeBriefOption.effect === "reply"
                                ? messages.home_review_brief_draft_label()
                                : messages.home_review_brief_plan_label()
                            }
                            onChange={(value) =>
                              setEditedDrafts((current) => ({
                                ...current,
                                [itemDraftKey]: value,
                              }))
                            }
                            testId={`fp-editor-${item.id}`}
                            value={itemDraftValue ?? activeBriefOption.draft}
                          />
                        </div>
                      ) : item.brief.options.length === 1 &&
                        activeBriefOption.label.trim().toLowerCase() !==
                          item.title.trim().toLowerCase() ? (
                        <div className="comma-fp-card-field">
                          {windowLabel(messages.home_deck_prompt())}
                          <p className="comma-fp-brief-single-choice">
                            {activeBriefOption.label}
                          </p>
                        </div>
                      ) : null}
                    </section>
                  ) : null}
                </>
              ) : item.body.kind === "draft_reply" ? (
                <>
                  {deckInWindow || hasReplyContext ? (
                    <section className="comma-fp-card-block">
                      {windowLabel(messages.home_deck_context())}
                      {item.body.draft.recipient || item.body.draft.subject ? (
                        <dl className="comma-fp-meta-grid">
                          {item.body.draft.recipient ? (
                            <div className="comma-fp-meta-row">
                              <dt className="comma-fp-meta-label">
                                {messages.home_review_field_to()}
                              </dt>
                              <dd className="comma-fp-meta-value">
                                <span className="comma-fp-card-meta-strong">
                                  {item.body.draft.recipient}
                                </span>
                                {item.body.draft.cc ? (
                                  <span className="comma-fp-card-meta-muted">
                                    {messages.home_review_field_cc({
                                      value: item.body.draft.cc,
                                    })}
                                  </span>
                                ) : null}
                              </dd>
                            </div>
                          ) : null}
                          {item.body.draft.subject ? (
                            <div className="comma-fp-meta-row">
                              <dt className="comma-fp-meta-label">
                                {isZh ? "主题" : "Subject"}
                              </dt>
                              <dd className="comma-fp-meta-value comma-fp-card-subject-value">
                                {item.body.draft.subject}
                              </dd>
                            </div>
                          ) : null}
                        </dl>
                      ) : null}
                      {/* The channel it goes to; the original opens from the header. */}
                      {!item.body.draft.subject && item.body.draft.channelLabel ? (
                        <span className="comma-fp-card-ref-title">
                          {item.body.draft.channelLabel}
                        </span>
                      ) : null}
                      {item.body.draft.contextExcerpt ? (
                        <div className="comma-fp-card-context-section">
                          <OriginMeta
                            author={draftOriginAuthor}
                            authorAvatarRef={item.origin?.authorAvatarRef}
                            relationship={originRelationLabel}
                            relationshipTone={originRelationTone}
                            testId={`fp-origin-${item.id}`}
                            time={originTimeLabel}
                          />
                          <blockquote
                            className="comma-fp-quote comma-fp-card-context-strip"
                            data-threaded={draftOriginAuthor ? "true" : undefined}
                          >
                            <HomeReviewProse
                              plainClassName="comma-fp-card-context-text"
                              text={stripDuplicateAuthorPrefix(
                                item.body.draft.contextExcerpt,
                                draftOriginAuthor
                              )}
                            />
                          </blockquote>
                        </div>
                      ) : null}
                    </section>
                  ) : null}

                  <section className="comma-fp-card-block comma-fp-card-field">
                    {windowLabel(messages.home_review_draft_reply_tag())}
                    <HomeEditableDraft
                      label={messages.home_review_draft_editor_label()}
                      onChange={(value) =>
                        setEditedDrafts((current) => ({ ...current, [item.id]: value }))
                      }
                      testId={`fp-editor-${item.id}`}
                      value={itemDraftValue ?? item.body.draft.body}
                    />
                  </section>
                </>
              ) : item.body.kind === "field_diff" ? (
                <>
                  <section className="comma-fp-card-block">
                    {windowLabel(messages.home_deck_context())}
                    <HomeFieldDiffTable fields={item.body.diff.fields} />
                  </section>

                  {item.body.diff.commentDraft !== undefined ? (
                    <section className="comma-fp-card-block comma-fp-card-field">
                      {/* With no comment yet, the add button says it all. */}
                      {(itemDraftValue ?? item.body.diff.commentDraft).trim() ? (
                        <span className="comma-fp-card-block-label">
                          {messages.home_review_comment_label()}
                        </span>
                      ) : null}
                      <HomeEditableDraft
                        label={messages.home_review_comment_label()}
                        onChange={(value) =>
                          setEditedDrafts((current) => ({
                            ...current,
                            [item.id]: value,
                          }))
                        }
                        testId={`fp-editor-${item.id}`}
                        value={itemDraftValue ?? item.body.diff.commentDraft}
                      />
                    </section>
                  ) : null}
                </>
              ) : item.body.kind === "automation_proposal" ? (
                <>
                  <section className="comma-fp-card-block">
                    {windowLabel(messages.home_deck_context())}
                    <dl className="comma-fp-diff-table">
                      <div className="comma-fp-diff-row">
                        <dt className="comma-fp-diff-label">
                          {messages.home_review_spec_name()}
                        </dt>
                        <dd className="comma-fp-diff-to">{item.body.spec.name}</dd>
                      </div>
                      {item.body.spec.scope ? (
                        <div className="comma-fp-diff-row">
                          <dt className="comma-fp-diff-label">
                            {messages.home_review_spec_scope()}
                          </dt>
                          <dd className="comma-fp-spec-val">{item.body.spec.scope}</dd>
                        </div>
                      ) : null}
                      <div className="comma-fp-diff-row">
                        <dt className="comma-fp-diff-label">
                          {messages.home_review_spec_schedule()}
                        </dt>
                        <dd className="comma-fp-spec-val">{item.body.spec.schedule}</dd>
                      </div>
                    </dl>
                  </section>
                  <section className="comma-fp-card-block comma-fp-card-field">
                    {windowLabel(messages.home_review_spec_prompt())}
                    <p className="comma-fp-card-prompt">{item.body.spec.prompt}</p>
                  </section>
                </>
              ) : itemTask ? (
                // A Task's card is its result: the summary it came with, else what
                // its Worker wrote, read for the card. Details sit in the footer.
                <section className="comma-fp-card-block">
                  {windowLabel(messages.home_deck_context())}
                  {item.body.summary ? (
                    <HomeReviewResult
                      testId={`fp-task-result-${itemTask.id}`}
                      text={item.body.summary}
                    />
                  ) : (
                    renderTaskPreview?.({
                      active: deckOpen,
                      // Only the card on top is shown, so it reads at once: one
                      // read per card the reader turns to, kept by the core
                      // (task-conversations.ts), however long the deck is.
                      eager: true,
                      item,
                      openDetail: () => handleOpenItemTask(item),
                      task: itemTask,
                    })
                  )}
                </section>
              ) : (
                <>
                  {sourceQuote ? (
                    <section className="comma-fp-card-block">
                      {windowLabel(messages.home_deck_context())}
                      <OriginMeta
                        author={item.origin?.author}
                        authorAvatarRef={item.origin?.authorAvatarRef}
                        relationship={originRelationLabel}
                        relationshipTone={originRelationTone}
                        testId={`fp-origin-${item.id}`}
                        time={originTimeLabel}
                      />
                      {sourceQuote}
                    </section>
                  ) : null}
                  {asksFor ? (
                    <section className="comma-fp-card-block comma-fp-card-field">
                      {windowLabel(messages.home_deck_prompt())}
                      <p
                        className="comma-fp-card-prompt"
                        data-testid={`fp-prompt-${item.id}`}
                      >
                        {asksFor}
                      </p>
                    </section>
                  ) : null}
                </>
              )}
            </div>
          </ScrollArea>
        ) : null}

        {/* The decision: in the left side, a single unified row (Tell Comma… +
            primary CTA while idle; Tell Comma… expands with ↑ while active). */}
        <footer
          className="comma-fp-card-footer"
          data-ask-active={isAskActive ? "true" : undefined}
        >
          {!deckInWindow && tellComma ? (
            tellComma
          ) : (
            <div
              className="comma-fp-card-secondary-actions"
              data-foldable={isTaskCard ? undefined : "true"}
            >
              {deckInWindow ? leaveIt : null}
              {deckInWindow ? tellComma : null}
              {editInChat}
              {itemTask ? (
                <button
                  className="comma-fp-deck-action"
                  data-testid={`fp-details-${item.id}`}
                  onClick={(event) => handleOpenItemTask(item, event)}
                  type="button"
                >
                  {deckInWindow ? <ArrowUpRightIcon aria-hidden /> : null}
                  <span>{messages.home_review_task_details()}</span>
                </button>
              ) : null}
            </div>
          )}

          {/* In the left side every action has the room to stand by name. */}
          {isTaskCard || !deckInWindow ? null : (
            <MenuTrigger>
              <Tooltip content={messages.home_review_more_actions()} placement="top">
                <AriaButton
                  aria-label={messages.home_review_more_actions()}
                  className="comma-fp-deck-action comma-fp-card-more"
                  data-active={isStaged ? "true" : undefined}
                  data-testid={`fp-more-${item.id}`}
                >
                  <MoreHorizontalIcon aria-hidden />
                </AriaButton>
              </Tooltip>
              <MenuPopover placement="top start">
                <Menu
                  aria-label={messages.home_review_more_actions()}
                  onAction={(key) => {
                    if (key === "discuss") {
                      handleDiscussInRouter(item);
                      return;
                    }
                    if (key === "dismiss") {
                      handleDismiss(item);
                      return;
                    }
                  }}
                >
                  <MenuItem
                    icon={<ChatBubbleIcon />}
                    id="discuss"
                    shortcut={
                      isStaged ? (
                        <CheckLargeIcon aria-hidden className="size-3.5" />
                      ) : undefined
                    }
                    textValue={messages.home_review_edit_in_chat()}
                  >
                    {messages.home_review_edit_in_chat()}
                  </MenuItem>
                  <MenuSeparator />
                  <MenuItem
                    icon={<CheckLargeIcon />}
                    id="dismiss"
                    textValue={markDoneLabel}
                  >
                    {markDoneLabel}
                  </MenuItem>
                </Menu>
              </MenuPopover>
            </MenuTrigger>
          )}

          <div
            aria-hidden={isAskActive || undefined}
            className="comma-fp-card-primary-group"
            inert={isAskActive || undefined}
          >
            {/* Reworded text goes back to the card's own with one quiet press. */}
            {isDraftEdited ? (
              <button
                className="comma-fp-card-reset-btn"
                data-testid={`fp-reset-${item.id}`}
                onClick={() =>
                  setEditedDrafts((current) => {
                    const next = { ...current };
                    delete next[itemDraftKey];
                    return next;
                  })
                }
                type="button"
              >
                {messages.home_review_edit_reset()}
              </button>
            ) : null}
            {/* No hover preview of what it sends: the card above it shows the
                choice and the reply it carries, and the preview covered them. */}
            {primaryButton}
          </div>
        </footer>
      </article>
    );
  };

  const deckLabel = messages.home_deck_title();
  const greetingDateLabel = useMemo(() => {
    try {
      return new Intl.DateTimeFormat(locale, {
        weekday: "short",
        month: "short",
        day: "numeric",
      }).format(new Date(uiClock.now()));
    } catch {
      return "";
    }
  }, [locale]);
  const greetingTitle = greetingName
    ? briefingGreeting(messages, greetingName)
    : messages.recommendations_fallback_title();
  const greetingSubtitle =
    deckItems.length > 0
      ? messages.home_greeting_pending({ count: deckItems.length })
      : messages.home_decide_none();

  const stackDepth = Math.min(Math.max(deckItems.length - 1, 0), 2);

  // The briefing's refresh, at the reel's corner beside its close.
  const refreshControl = onRefreshBriefing ? (
    <Tooltip content={messages.home_review_refresh_briefing()} placement="bottom">
      <AriaButton
        aria-label={messages.home_review_refresh_briefing()}
        className="comma-fp-refresh-btn"
        data-refreshing={isRefreshingBriefing || flushingRefresh ? "true" : undefined}
        data-testid="fp-refresh-briefing"
        isDisabled={isRefreshingBriefing || flushingRefresh || refreshBriefingDisabled}
        onPress={() => void handleRefreshBriefing()}
      >
        {isRefreshingBriefing || flushingRefresh ? (
          <LoadingCircleIcon aria-hidden className="motion-safe:animate-spin" />
        ) : (
          <ReloadIcon aria-hidden />
        )}
      </AriaButton>
    </Tooltip>
  ) : null;

  // What was just settled, with its Undo when there is one.
  const settledNote = lastCompleted ? (
    <div
      className="comma-fp-settled-banner"
      data-testid="fp-settled-banner"
      key={lastCompleted.id}
      ref={settledNoteRef}
    >
      <CircleCheckIcon aria-hidden className="comma-review-settled-icon" />
      <span className="comma-review-settled-text">{lastCompleted.summary}</span>
      {lastCompleted.kind === "completed" ? null : (
        <button
          className="comma-review-undo-button"
          data-testid="fp-settled-undo"
          onClick={() => handleUndoSettled(lastCompleted)}
          type="button"
        >
          {messages.home_review_undo()}
        </button>
      )}
    </div>
  ) : null;

  const deckEmpty =
    briefing && !justCleared && !briefing.envelope?.snapshot ? (
      // No briefing made yet: the card says what it waits for (an
      // app to read, a run).
      <div className="comma-fp-deck-empty" data-testid="fp-briefing-empty">
        <RecommendationsNoBriefing
          discovering={briefing.discovering}
          envelope={briefing.envelope}
          isRefreshing={isRefreshingBriefing}
          onConnectApps={onConnectApps}
        />
      </div>
    ) : (
      // Pure typographic cleared state matching Comma's calm empty grammar.
      <div className="comma-fp-deck-empty" data-testid="fp-cleared-state">
        <div
          className="comma-fp-cleared-copy"
          data-celebrating={justCleared ? "true" : undefined}
          data-testid="routines-cleared"
        >
          <p className="comma-fp-cleared-title">{messages.home_deck_cleared_title()}</p>
          <p className="comma-fp-cleared-detail">
            {messages.home_deck_cleared_detail()}
          </p>
        </div>
      </div>
    );

  // No frame around the deck: the card floats on the scrim by itself; the
  // reel around it counts and steps it and holds its refresh.
  const decisionDeckView = (
    // oxlint-disable-next-line jsx-a11y/no-static-element-interactions -- Left/Right switch cards anywhere in the deck window; each card and control keeps its own keyboard role.
    <div
      className="comma-fp-deck-hemisphere"
      data-testid="fp-deck-hemisphere"
      onKeyDown={handleDeckKeyDown}
      ref={deckViewRef}
      tabIndex={-1}
    >
      <div className="comma-fp-deck-view">
        {/* What was just settled, with its Undo when there is one: a floating
            toast anchored above the card so it stays out of the bottom bar's
            way and never shifts the card when it comes or goes. */}
        <div className="comma-fp-deck-note-slot">{settledNote}</div>
        <div className="comma-fp-deck-stage">
          {activeItem ? (
            // One card on top; the sheets under it say how many more wait.
            // oxlint-disable-next-line jsx-a11y/no-static-element-interactions -- dragging the card is a pointer shortcut for the Previous/Next buttons and arrow keys.
            <div
              className="comma-fp-feed comma-fp-stack"
              data-depth={stackDepth}
              data-testid="fp-card-feed"
              onClickCapture={deckSwipe.onClickCapture}
              onPointerDown={deckSwipe.onPointerDown}
              ref={feedRef}
            >
              <div aria-hidden className="comma-fp-stack-layer" data-layer="2" />
              <div aria-hidden className="comma-fp-stack-layer" data-layer="1" />
              {renderFeedCard(activeItem)}
              <div aria-hidden className="comma-fp-feed-ghosts" />
            </div>
          ) : (
            <div className="comma-fp-deck-empty-card">
              <div className="comma-fp-empty-close">{deckCloseButton}</div>
              {deckEmpty}
            </div>
          )}
        </div>
      </div>
    </div>
  );

  const linkContextMenu = (
    <LinkContextMenu
      disabledActions={linkMenuDisabledActions}
      isOpen={isLinkMenuOpen}
      labels={linkMenuLabels}
      onAction={handleLinkMenuAction}
      onOpenChange={handleLinkMenuOpenChange}
      pointerOffsets={linkMenuPointerOffsets}
      triggerRef={linkMenuAnchorRef}
    />
  );

  // The decisions deck in the reel: the deck draws its card and keeps its
  // place; the reel runs the card's actions from their keys.
  const decisionActions = (item: HomeReviewItem | undefined) => {
    if (!item) return [];
    const task = item.task;
    return [
      {
        id: "primary",
        label: primaryLabelFor(item),
        icon: task ? <CheckLargeIcon /> : <ArrowUpRightIcon />,
        shortcut: "Enter",
        primary: true,
        disabled: busyIds.has(item.id),
        onPress: () => void handleExecute(item),
      },
      task
        ? {
            // The Worker's conversation opens beside Home, to answer it there.
            id: "reply",
            label: isZh ? "回复 Worker" : "Reply",
            icon: <ChatBubbleIcon />,
            shortcut: "d",
            onPress: () => {
              clearTheWay();
              if (onPreviewTask) onPreviewTask(task);
              else handleOpenItemTask(item);
            },
          }
        : {
            id: "discuss",
            label: isZh ? "讨论" : "Discuss",
            icon: <ChatBubbleIcon />,
            shortcut: "d",
            // D goes to the card's own line for Comma; without one, the
            // card's prompt is staged in the composer.
            onPress: () => {
              const field = onAskRouter
                ? document.querySelector<HTMLInputElement>(
                    `[data-testid="fp-ask-${CSS.escape(item.id)}"]`
                  )
                : null;
              if (field) field.focus();
              else handleDiscussInRouter(item);
            },
          },
      ...(task
        ? []
        : [
            {
              id: "done",
              label: isZh ? "已处理" : "Done",
              icon: <CheckLargeIcon />,
              shortcut: "e",
              onPress: () => void handleDismiss(item),
            },
          ]),
    ];
  };

  const deckStage: HomeReelStage = {
    node: decisionDeckView,
    current: activeIndex,
    total: deckItems.length,
    peers: deckItems.map((item) => ({
      id: item.id,
      glyph: <DeckItemGlyph item={item} />,
      source: item.origin?.channel ?? shortSourceName(item.sourceLabel),
      title: item.title,
      summary: peerSummary(item),
      card: renderDeckGlance(item),
    })),
    actions: decisionActions(activeItem),
    onStep: goToCard,
    navTestId: "fp-deck",
    positionLabel:
      activeIndex >= 0
        ? messages.home_deck_position({
            current: activeIndex + 1,
            total: deckItems.length,
          })
        : undefined,
  };

  const greetingColumn = (
    <HomeDeskReminders
      calendarConnected={calendarConnected}
      collaborations={collaborations}
      currentUserId={currentUserId}
      discovering={briefing?.discovering}
      envelope={briefing?.envelope}
      head={{
        active: surfaceActive,
        date: greetingDateLabel,
        decide: {
          label: greetingSubtitle,
          title: greetingSubtitle,
          open: decidesHere,
          trailing: decidesHere ? (
            <>
              {settledNote}
              {refreshControl}
            </>
          ) : null,
          view: decidesHere ? (
            <HomeDecidePane
              actions={deckStage.actions}
              cards={deckItems.map((item) => ({
                id: item.id,
                node: renderFeedCard(item),
              }))}
              empty={deckEmpty}
              onRead={setActiveId}
              onStep={goToCard}
              reading={activeItem?.id}
            />
          ) : null,
          onOpen: openDeck,
          onClose: closeDeck,
        },
        greeting: greetingTitle,
      }}
      items={deckItems}
      onAsk={onAskRouter}
      onOpenWidget={onOpenWidget}
      onCloseCollaboration={onCloseCollaboration}
      onConnectApps={onConnectApps}
      onFocusItem={focusItem}
      onLeaveCollaboration={onLeaveCollaboration}
      onLinkContextMenu={handleDailyLinkContextMenu}
      onOpenCollaboration={onOpenCollaboration}
      onOpenTask={onOpenTaskPage}
      onOpenTasks={onOpenTasks}
      onOpenUrl={onOpenUrl}
      people={people}
      peopleEnabled={peopleEnabled}
      tasks={tasks}
      upcomingMeetings={upcomingMeetings}
      upcomingMeetingsError={upcomingMeetingsError}
      upcomingMeetingsLoading={upcomingMeetingsLoading}
      workspaceId={workspaceId}
    />
  );

  const routerChat = renderRouterChat ? (
    <HomeRailFoldProvider state={routerChatRailState}>
      {renderRouterChat({
        activeItemId: activeItem?.id,
        deckCollapsed,
        focusItem,
        isEmptyWorkspace: !hasDeckContent,
        onClearStagedContext: () => setStagedContext(undefined),
        onToggleDeck: toggleDeck,
        stagedContext,
      })}
    </HomeRailFoldProvider>
  ) : null;

  return (
    <RouteSplit
      active={surfaceActive}
      // A narrow window goes to the composer that writes about a widget, and back after.
      canvasPage={writesWidget ? "widget" : "chat"}
      canvasWants={threadDocked ? commaHomeThreadCanvasWidth : undefined}
      holdCanvas
      label={greetLabel}
      minWidthOverride={decidesHere ? homeDecideMinWidth : undefined}
      page="home"
      sidebar={
        <div
          className="comma-fp-side"
          data-onboarding-hold={onboardingOpen ? "true" : undefined}
        >
          {greetingColumn}
        </div>
      }
    >
      <div
        className="comma-fp-desk"
        ref={setDeskNode}
        data-deck-collapsed={deckCollapsed ? "true" : "false"}
        data-deck-mode={deckMode}
        data-onboarding-hold={onboardingOpen ? "true" : undefined}
        data-testid="home-first-principles"
      >
        <HomeRailFoldProvider state={deskRailState}>
          <HomeLayout testId="home-desk-layout">
            {/* Main column: Always-On Proactive Router Chat */}
            <section
              aria-label={isZh ? "Comma 对话与主动提醒" : "Comma Router Chat"}
              className="comma-home-chat comma-fp-chat-hemisphere"
            >
              <HomeDeckPill
                count={deckItems.length}
                expanded={deckOpen}
                label={deckLabel}
                onOpen={openDeck}
              />
              <div className="comma-fp-chat-body" data-testid="fp-router-hemisphere">
                {routerChat}
              </div>
            </section>
            {/* Only while a thread shows (or leaves): otherwise Home is one column. */}
            {threadHost?.kind === "home" && threadHost.shown ? (
              <HomeRail
                id={THREAD_PANEL_ID}
                label={messages.router_thread_region()}
                name={THREAD_RAIL}
              >
                <div
                  className="comma-home-thread-dock"
                  data-open={threadDocked ? "true" : undefined}
                  data-testid="home-thread-dock"
                  ref={setThreadDock}
                />
              </HomeRail>
            ) : null}
            {/* Mounted only while the thread is docked: a closing or folding thread leaves no edge behind. */}
            {threadDocked ? (
              <HomeThreadResizeHandle
                edge="seam"
                onWidthChange={changeThreadWidth}
                width={threadWidth}
              />
            ) : null}
          </HomeLayout>
        </HomeRailFoldProvider>
        {threadHost?.kind === "home" ? (
          <HomeThreadDrawer
            label={messages.router_thread_region()}
            onWidthChange={changeThreadWidth}
            open={threadDrawn}
            ref={setThreadDrawer}
            width={threadWidth}
          />
        ) : null}
        <HomeReel
          label={deckLabel}
          onClose={closeDeck}
          open={deckOpen && !decidesHere}
          stage={deckStage}
          testId="fp-deck-sheet"
          tools={refreshControl}
        >
          {deckOpen && !decidesHere ? linkContextMenu : null}
        </HomeReel>
        {deckOpen && !decidesHere ? null : linkContextMenu}
      </div>
    </RouteSplit>
  );
});

/**
 * With the sidebar out of sight (a narrow window, or the reader's fold) the greeting's button is too: the deck
 * window's own button stands in for it over Router Chat.
 */
function HomeDeckPill({
  count,
  expanded,
  label,
  onOpen,
}: {
  count: number;
  expanded: boolean;
  label: string;
  onOpen: () => void;
}) {
  if (useSidebarShown()) return null;
  return (
    <button
      aria-expanded={expanded}
      aria-haspopup="dialog"
      className="comma-fp-deck-pill"
      data-testid="fp-deck-pill"
      onClick={onOpen}
      type="button"
    >
      <span>{label}</span>
      {count > 0 ? <span className="comma-fp-deck-pill-count">{count}</span> : null}
    </button>
  );
}

/**
 * Whether the route is too narrow for the thread beside the chat, with the page's sidebar out of the way: the thread
 * then slides over the chat. Judged while no thread is open too, so one opens in the place it keeps. Sets state only
 * where the answer flips, never per frame of a drag.
 */
function useHomeThreadOverChat(
  active: boolean,
  deskRef: RefObject<HTMLElement | null>
): boolean {
  const [over, setOver] = useState(false);
  useLayoutEffect(() => {
    const route = deskRef.current?.closest<HTMLElement>(".comma-route-split");
    if (!active || !route) return undefined;
    const measure = () => {
      if (route.clientWidth > 0) setOver(!homeThreadFitsBeside(route.clientWidth));
    };
    measure();
    if (typeof ResizeObserver === "undefined") return undefined;
    const observer = new ResizeObserver(measure);
    observer.observe(route);
    return () => observer.disconnect();
  }, [active, deskRef]);
  return over;
}
