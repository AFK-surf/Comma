import type { UpcomingMeetingItem } from "@comma/core/contract";
import { formatDate, formatRelativeDate, type CommaLocale } from "@comma/i18n";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import type {
  RecommendationBriefOption,
  RecommendationEnvelope,
} from "@comma/recommendation-contract";
import { uiClock, type CancelUiTimer } from "@comma/ui/clock";
import {
  ArrowUpRightIcon,
  BellIcon,
  BubbleAlertIcon,
  CalendarRepeatIcon,
  ChatBubbleIcon,
  CheckLargeIcon,
  CircleCheckIcon,
  ClockIcon,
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
  type MouseEvent,
  type ReactNode,
} from "react";
import { Button as AriaButton } from "react-aria-components";
import { normalizeProviderBrandName } from "@comma/ui/components/provider-brand-logos";
import { useChatSidebarOpen } from "../chat-sidebar/ChatSidebarContext";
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
import { RoutinesCleared } from "../recommendations/RoutinesCleared";
import {
  commaHomeGreetPreferredMinWidth,
  commaHomeRailFoldsOpen,
  type CommaHomeRailName,
} from "../shellGeometry";
import { useCommaSidebar } from "../sidebar/SidebarContext";
import { useOnboardingOpen } from "../onboarding/onboardingPresence";
import type { TaskViewModel } from "../tasks/useWorkspaceTasks";
import { toggleHomeDeskCollapsed, useHomeDeskCollapsed } from "./homeDeskCollapse";
import { HomeDailyReminders } from "./HomeDailyReminders";
import {
  HomeLayout,
  HomeRail,
  HomeRailFoldProvider,
  type CommaHomeRailState,
} from "./HomeRailFolds";
import { HomeRailCollapseHandle } from "./HomeRailHandle";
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
  stripDuplicateAuthorPrefix,
  type HomeReviewItem,
  type OriginRelationshipTone,
} from "./homeReviewModels";
import {
  getSnoozePresets,
  snoozeReviewItem,
  unsnoozeReviewItem,
  useSnoozedReviewItems,
  type ReviewSnoozeEntry,
  type ReviewSnoozePreset,
} from "./reviewSnooze";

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

export interface HomeFirstPrinciplesProps {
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
  onOpenSource?: ((item: HomeReviewItem) => void) | undefined;
  onOpenUrl?:
    | ((url: string, options?: { sourceId?: string | undefined }) => void)
    | undefined;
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
   * `active`: the deck is open, so the preview may read; `eager`: the card is
   * among the deck's first Task cards, which read without being asked;
   * `openDetail` opens the Task in place of the deck.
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
 * be taken back offers Undo: a dismiss not yet sent, a local snooze. An
 * approval or a message sent to Comma cannot be, so it says so and fades.
 */
type SettledRecord =
  | { id: string; kind: "completed"; summary: string }
  | { dismissKey: string; id: string; kind: "dismissed"; summary: string }
  | {
      id: string;
      kind: "snoozed";
      summary: string;
      snooze: { kind: HomeReviewItem["kind"]; key: string };
    };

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
export const DISMISS_UNDO_WINDOW_MS = 5000;
/** A note with nothing to undo stays this long. */
const SETTLED_NOTICE_MS = 4000;

/**
 * A card's header wears the colour of the platform it comes from (a Gmail
 * reply, a Linear issue); Comma's own cards (Tasks, automations) and platforms
 * without a colour of their own (Notion) stay neutral grey.
 */
const CARD_HEADER_BRANDS: Readonly<Record<string, string>> = {
  gmail: "gmail",
  googlemail: "gmail",
  outlook: "outlook",
  microsoft: "outlook",
  microsoftoutlook: "outlook",
  linear: "linear",
  slack: "slack",
  github: "github",
  googlecalendar: "calendar",
  calendar: "calendar",
  discord: "discord",
  jira: "atlassian",
  confluence: "atlassian",
  feishu: "feishu",
  lark: "feishu",
  telegram: "telegram",
  whatsapp: "whatsapp",
};

function cardHeaderBrand(item: HomeReviewItem): string | undefined {
  const app = normalizeProviderBrandName(item.source?.appId);
  return app ? CARD_HEADER_BRANDS[app] : undefined;
}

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

const FP_EASE_OUT = "cubic-bezier(0.23, 1, 0.32, 1)";

/** One line of a prompt for a tooltip: its start, whitespace folded. */
function previewLine(text: string, max = 120): string {
  const line = text.replace(/\s+/g, " ").trim();
  return line.length > max ? `${line.slice(0, max - 1)}…` : line;
}

function isInteractiveCardTarget(target: EventTarget | null): boolean {
  if (!(target instanceof Element)) return false;
  return Boolean(
    target.closest(
      'button, a, input, textarea, select, [role="button"], [role="menuitem"], [contenteditable="true"], .comma-fp-card-footer'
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

function prefersReducedMotion(): boolean {
  return (
    typeof window !== "undefined" &&
    typeof window.matchMedia === "function" &&
    window.matchMedia("(prefers-reduced-motion: reduce)").matches
  );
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

function findCard(feed: HTMLElement, id: string): HTMLElement | undefined {
  for (const el of feed.querySelectorAll<HTMLElement>("[data-fp-card-id]")) {
    if (el.dataset.fpCardId === id) return el;
  }
  return undefined;
}

/**
 * Leaves an inert, fading copy of a card where it stood while React removes
 * the real one, so the cards below glide (FLIP) into its slot instead of the
 * card blinking out. Opacity and transform only.
 */
function playCardExit(feed: HTMLElement | null, id: string) {
  if (!feed || prefersReducedMotion()) return;
  const card = findCard(feed, id);
  const layer = feed.querySelector<HTMLElement>(".comma-fp-feed-ghosts");
  if (!card || !layer || typeof card.animate !== "function") return;
  const ghost = card.cloneNode(true) as HTMLElement;
  const sourceFields = card.querySelectorAll("textarea");
  ghost.querySelectorAll("textarea").forEach((field, index) => {
    field.value = sourceFields[index]?.value ?? field.value;
  });
  for (const node of [ghost, ...ghost.querySelectorAll("[data-testid]")]) {
    node.removeAttribute("data-testid");
  }
  ghost.removeAttribute("data-fp-card-id");
  ghost.setAttribute("aria-hidden", "true");
  ghost.inert = true;
  ghost.classList.add("comma-fp-feed-ghost");
  ghost.style.top = `${card.offsetTop}px`;
  ghost.style.width = `${card.offsetWidth}px`;
  ghost.style.height = `${card.offsetHeight}px`;
  layer.append(ghost);
  const remove = () => ghost.remove();
  ghost
    .animate(
      [
        { opacity: 1, transform: "scale(1)" },
        { opacity: 0, transform: "scale(0.98)" },
      ],
      { duration: 180, easing: FP_EASE_OUT, fill: "forwards" }
    )
    .finished.then(remove, remove);
}

/**
 * The deck's first Task cards read their result as soon as they show; the
 * ones past them wait for the reader to ask. One read per card, kept by the
 * core (task-conversations.ts), so a deck of any length starts at most this many.
 */
const EAGER_TASK_PREVIEWS = 8;

/** The deck is Home's trailing rail: the native Tasks seam folds and resizes it. */
const DECK_RAIL: CommaHomeRailName = "tasks";
const DECK_PANEL_ID = "comma-home-desk-panel";
/** At or below this desk width the deck folds away and Router Chat takes the desk. */
const DECK_NARROW_MAX_WIDTH = 820;

/** The deck's first width: a little under half of the window, as the deck and
 * the chat carry equal weight. The reader's drag replaces it. */
function initialDeckWidth(): number {
  const viewport = typeof window === "undefined" ? 1440 : window.innerWidth;
  return Math.round(Math.min(640, Math.max(420, (viewport - 96) * 0.42)));
}

/** Router Chat inside the desk has no rails of its own: both fold away, so its
 * HomeLayout neither holds the chat's width nor animates a track. */
const routerChatRailState: CommaHomeRailState = {
  collapsed: commaHomeRailFoldsOpen,
  folds: { greet: true, tasks: true },
  toggleCollapsed: () => {},
};

/**
 * Whether the desk is too narrow to hold the deck beside Router Chat. Sets
 * state only when the answer flips, never per frame of a window drag.
 *
 * The Chat Sidebar beside it takes its width in one step, so the fold has to
 * land in the commit that opens or closes the sidebar (or brings Home back
 * into view), before the browser paints. Waiting for ResizeObserver lets a
 * frame paint with the deck still open beside the opened sidebar (crushing
 * Router Chat) or still folded after closing (centering Router Chat behind
 * the exiting sidebar).
 */
function useDeskNarrow(
  surfaceActive: boolean
): [boolean, (node: HTMLDivElement | null) => void] {
  const [narrow, setNarrow] = useState(false);
  const [node, setNode] = useState<HTMLDivElement | null>(null);
  const trailingOpen = useChatSidebarOpen();
  const { collapsed: leftCollapsed } = useCommaSidebar();
  useLayoutEffect(() => {
    if (!surfaceActive || !node || typeof ResizeObserver === "undefined") {
      return undefined;
    }
    const measure = () => {
      const width = node.clientWidth;
      if (width > 0) setNarrow(width <= DECK_NARROW_MAX_WIDTH);
    };
    measure();
    const observer = new ResizeObserver(measure);
    observer.observe(node);
    return () => observer.disconnect();
  }, [leftCollapsed, node, surfaceActive, trailingOpen]);
  return [narrow, setNode];
}
/**
 * First-Principles Redesigned Home (Two-Hemisphere Executive Desk):
 *
 * - Router Chat (Living Proactive Router Chat): always-on, full-height Router
 *   Chat to the left of the deck; with the deck folded it centres in Home.
 * - Trailing rail (Scrollable Editorial Decision Feed):
 *   a normal vertical scroll stream of crisp, single-surface editorial cards
 *   (soft brand-tinted header strip, hairline dividers, zero nested grey boxes,
 *   strikethrough field diffs, inline-editable prose, and quiet `[Action] [💬] [🔔] [✓]`
 *   footer controls), the full height of the rail. It is Home's trailing rail: the
 *   native seam handle resizes it, folds it to the right edge and brings it
 *   back from there.
 */
export const HomeFirstPrinciples = memo(function HomeFirstPrinciples({
  briefing,
  calendarConnected = false,
  greetingName,
  items,
  onConnectApps,
  onDiscuss,
  onDismiss,
  onExecute,
  onOpenTaskPage,
  onOpenSource,
  onOpenUrl,
  onRefreshBriefing,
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
}: HomeFirstPrinciplesProps) {
  const messages = useCommaMessages();
  const locale = useCommaLocale();
  const onboardingOpen = useOnboardingOpen();
  const isZh =
    locale.toLowerCase().startsWith("zh") ||
    /[\u4e00-\u9fff]/.test(messages.tasks_all());

  const feedRef = useRef<HTMLDivElement | null>(null);
  const deskRef = useRef<HTMLDivElement | null>(null);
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
  const [deckWidth, setDeckWidth] = useState(initialDeckWidth);
  const [narrow, setDeskObserved] = useDeskNarrow(surfaceActive);
  // Folding the deck is the reader's choice on this desk alone, open until
  // they make it (homeDeskCollapse.ts). A desk too narrow for both folds the
  // deck the way a route folds a rail it cannot hold: no seam, Router Chat
  // takes the desk, and the deck is back once the desk is wide again unless
  // the reader folded it.
  const userDeckCollapsed = useHomeDeskCollapsed();
  const deckCollapsed = userDeckCollapsed || narrow;
  const userDeckCollapsedRef = useRef(userDeckCollapsed);
  userDeckCollapsedRef.current = userDeckCollapsed;
  const [completedMap, setCompletedMap] = useState<Record<string, string>>({});
  const [lastCompleted, setLastCompleted] = useState<SettledRecord | null>(null);
  const [dismissedIds, setDismissedIds] = useState<ReadonlySet<string>>(
    () => new Set()
  );
  const [editedDrafts, setEditedDrafts] = useState<Record<string, string>>({});
  const [selectedOptionByCard, setSelectedOptionByCard] = useState<
    Record<string, number>
  >({});
  const [expandedOriginalIds, setExpandedOriginalIds] = useState<ReadonlySet<string>>(
    () => new Set()
  );
  const [expandedTextIds, setExpandedTextIds] = useState<ReadonlySet<string>>(
    () => new Set()
  );
  const [activeId, setActiveId] = useState<string | undefined>(items[0]?.id);
  const [snoozedOpen, setSnoozedOpen] = useState(false);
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
  const pendingCardTopsRef = useRef<Map<string, number>>(undefined);
  const deckScrollRef = useRef<HTMLDivElement | null>(null);

  /** FLIP "first": where every card is painted right before a user action. */
  const captureCardTops = useCallback(() => {
    const feed = feedRef.current;
    if (!feed) return;
    const tops = new Map<string, number>();
    for (const card of feed.querySelectorAll<HTMLElement>("[data-fp-card-id]")) {
      if (card.dataset.fpCardId) {
        tops.set(card.dataset.fpCardId, card.getBoundingClientRect().top);
      }
    }
    pendingCardTopsRef.current = tops;
  }, []);

  const setFeedNode = useCallback((node: HTMLDivElement | null) => {
    feedRef.current = node;
    if (node) markLiveAfterMount(node);
  }, []);

  const setDeskNode = useCallback(
    (node: HTMLDivElement | null) => {
      deskRef.current = node;
      setDeskObserved(node);
      if (node) markLiveAfterMount(node);
    },
    [setDeskObserved]
  );

  const expandDeck = useCallback(() => {
    if (userDeckCollapsedRef.current) toggleHomeDeskCollapsed();
  }, []);

  const snoozedEntries = useSnoozedReviewItems(workspaceId);
  const snoozedKeys = useMemo(() => {
    const map = new Map<string, ReviewSnoozeEntry>();
    for (const entry of snoozedEntries) map.set(`${entry.kind}:${entry.key}`, entry);
    return map;
  }, [snoozedEntries]);

  const deckItems = useMemo(
    () =>
      items.filter(
        (item) =>
          !completedMap[item.id] &&
          !dismissedIds.has(dismissKeyFor(item)) &&
          !snoozedKeys.has(`${item.kind}:${item.snoozeKey}`)
      ),
    [completedMap, dismissedIds, items, snoozedKeys]
  );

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

  const focusItem = useCallback(
    (id: string) => {
      captureCardTops();
      // A card anchor in Router Chat brings a folded deck back first.
      expandDeck();
      setSnoozedOpen(false);
      setActiveId(id);
      setFlash((current) => ({ id, turn: (current?.turn ?? 0) + 1 }));
      uiClock.frame(() => {
        const container = feedRef.current;
        const viewport = deckScrollRef.current;
        const card = container ? findCard(container, id) : undefined;
        if (!card || !viewport) return;
        // Scroll the feed only. scrollIntoView would also scroll the Home
        // layout and the rail track while the deck is still unfolding.
        const viewportBox = viewport.getBoundingClientRect();
        const cardBox = card.getBoundingClientRect();
        const above = cardBox.top - viewportBox.top - 12;
        const below = cardBox.bottom - viewportBox.bottom + 12;
        const delta = above < 0 ? above : below > 0 ? Math.min(below, above) : 0;
        if (delta === 0) return;
        const top = viewport.scrollTop + delta;
        if (typeof viewport.scrollTo === "function") {
          viewport.scrollTo({
            behavior: prefersReducedMotion() ? "auto" : "smooth",
            top,
          });
        } else {
          viewport.scrollTop = top;
        }
      });
    },
    [captureCardTops, expandDeck]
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
        case "start_task":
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
      const next = remaining[removedIndex] ?? remaining[0];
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
        dismiss: HomeFirstPrinciplesProps["onDismiss"];
        item: HomeReviewItem;
      }
    >()
  );
  const onDismissRef = useRef(onDismiss);
  onDismissRef.current = onDismiss;
  const sendDismiss = useCallback((dismissKey: string): Promise<void> => {
    const pending = pendingDismissRef.current.get(dismissKey);
    if (!pending) return Promise.resolve();
    pendingDismissRef.current.delete(dismissKey);
    pending.cancel();
    const sent = pending.dismiss?.(pending.item);
    return Promise.resolve(sent).then((ok) => {
      // The server kept it: the card comes back.
      if (ok !== false) return;
      setDismissedIds((prev) => {
        if (!prev.has(dismissKey)) return prev;
        const next = new Set(prev);
        next.delete(dismissKey);
        return next;
      });
    });
  }, []);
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
    setSelectedOptionByCard({});
    setExpandedOriginalIds(new Set());
    setExpandedTextIds(new Set());
    setStagedContext(undefined);
    setStagedByCard({});
    setJustCleared(false);
    setSnoozedOpen(false);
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
        playCardExit(feedRef.current, item.id);
        captureCardTops();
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
      captureCardTops,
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
      captureCardTops();
      if (record.kind === "dismissed") {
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
      } else {
        unsnoozeReviewItem(workspaceId, record.snooze.kind, record.snooze.key);
      }
      showSettled(null);
      setActiveId(record.id);
    },
    [captureCardTops, showSettled, workspaceId]
  );

  const handleSnooze = useCallback(
    (item: HomeReviewItem, preset: ReviewSnoozePreset) => {
      playCardExit(feedRef.current, item.id);
      captureCardTops();
      const time = `${preset.label} ${preset.timeText}`;
      snoozeReviewItem({
        key: item.snoozeKey,
        kind: item.kind,
        label: time,
        title: item.title,
        until: preset.until,
        workspaceId,
      });
      advanceAfterRemoving(item.id);
      showSettled(
        {
          id: item.id,
          kind: "snoozed",
          summary: messages.home_review_snoozed_toast({ time }),
          snooze: { kind: item.kind, key: item.snoozeKey },
        },
        DISMISS_UNDO_WINDOW_MS
      );
    },
    [advanceAfterRemoving, captureCardTops, messages, showSettled, workspaceId]
  );

  const handleDismiss = useCallback(
    (item: HomeReviewItem) => {
      const dismissKey = dismissKeyFor(item);
      playCardExit(feedRef.current, item.id);
      captureCardTops();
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
    [advanceAfterRemoving, captureCardTops, messages, sendDismiss, showSettled]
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
      if (activeOption) {
        onDiscuss?.(item, draftText, activeOption);
      } else {
        onDiscuss?.(item, text);
      }
    },
    [getActiveBriefOption, getDraftValue, isZh, onDiscuss]
  );

  // A decision card's Details open its Task beside Home, in the chat sidebar,
  // and the deck stays where it is (Cmd/Ctrl-click: the Task's own page).
  const handleOpenItemTask = useCallback(
    (item: HomeReviewItem, event?: MouseEvent) => {
      const task = item.task;
      if (!task) return;
      if ((event?.metaKey || event?.ctrlKey) && onOpenTaskPage) {
        onOpenTaskPage(task);
        return;
      }
      onOpenSource?.(item);
    },
    [onOpenSource, onOpenTaskPage]
  );

  const handleOpenReference = useCallback(
    (item: HomeReviewItem, explicitUrl?: string) => {
      const targetUrl = explicitUrl ?? item.sourceUrl;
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
    [onOpenSource, onOpenUrl]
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
      const desk = deskRef.current;
      if (!url || !desk) return;
      event.preventDefault();
      event.stopPropagation();
      linkMenuTargetRef.current = { openInComma, url };
      setLinkMenuCanOpenInComma(Boolean(openInComma));
      openLinkMenuAtPointer(
        desk,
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

  const snoozePresets = useMemo(
    () =>
      getSnoozePresets(uiClock.now(), locale, {
        laterToday: messages.home_review_snooze_later_today(),
        tomorrow: messages.home_review_snooze_tomorrow(),
        nextWeek: messages.home_review_snooze_next_week(),
      }),
    [locale, messages]
  );

  const hasDeckContent =
    deckItems.length > 0 || snoozedEntries.length > 0 || Boolean(lastCompleted);
  // Only the reader folds the deck: with nothing to decide it stays
  // open and says so, and its seam stays where they can fold it.
  const isClearedRail = !deckCollapsed && deckItems.length === 0;
  const deckMode = deckCollapsed ? "collapsed" : isClearedRail ? "cleared" : "active";

  // The deck rides Home's own rail machinery: the Tasks seam handle resizes
  // and folds it, the fold spring moves it, and Router Chat takes the room.
  const deskRailState = useMemo<CommaHomeRailState>(
    () => ({
      collapsed: { greet: false, tasks: userDeckCollapsed },
      folds: { greet: true, tasks: narrow },
      setWidth: (rail, width) => {
        if (rail === DECK_RAIL) setDeckWidth(width);
      },
      toggleCollapsed: (rail) => {
        if (rail === DECK_RAIL) toggleHomeDeskCollapsed();
      },
      widths: { greet: commaHomeGreetPreferredMinWidth, tasks: deckWidth },
    }),
    [deckWidth, narrow, userDeckCollapsed]
  );

  // FLIP for what nobody caused here: a card that arrives live (or leaves
  // from another device) and the settled bar's own expiry move the cards
  // around it. Each card's place in the deck's content (offsets: free of
  // scroll and of a transform still playing) is kept as it was last laid
  // out, refreshed whenever the feed resizes. When the cards or the bar
  // change, the cards that moved glide from that place to their new one, so
  // the list makes room instead of jumping. Only once the feed is live: a
  // first paint, a refetch on mount and another workspace stay static.
  const settledTopsRef = useRef<{ tops: Map<string, number>; workspace: string }>(
    undefined
  );
  const layoutKey = `${deckItems.map((item) => item.id).join("\n")}|${lastCompleted?.id ?? ""}`;
  useLayoutEffect(() => {
    const feed = feedRef.current;
    if (!feed) {
      settledTopsRef.current = undefined;
      return undefined;
    }
    const read = () => {
      const tops = new Map<string, number>();
      for (const card of feed.querySelectorAll<HTMLElement>("[data-fp-card-id]")) {
        if (card.dataset.fpCardId) {
          tops.set(card.dataset.fpCardId, feed.offsetTop + card.offsetTop);
        }
      }
      return tops;
    };
    const previous = settledTopsRef.current;
    const now = read();
    settledTopsRef.current = { tops: now, workspace: workspaceId };
    const unprompted = !pendingCardTopsRef.current;
    if (
      unprompted &&
      previous &&
      previous.workspace === workspaceId &&
      feed.dataset.live === "true" &&
      !prefersReducedMotion()
    ) {
      for (const card of feed.querySelectorAll<HTMLElement>("[data-fp-card-id]")) {
        const id = card.dataset.fpCardId ?? "";
        const from = previous.tops.get(id);
        const to = now.get(id);
        if (from === undefined || to === undefined) continue;
        if (Math.abs(from - to) < 0.5 || typeof card.animate !== "function") continue;
        card.animate(
          [{ transform: `translateY(${from - to}px)` }, { transform: "translateY(0)" }],
          { duration: 220, easing: FP_EASE_OUT }
        );
      }
    }
    if (typeof ResizeObserver === "undefined") return undefined;
    const observer = new ResizeObserver(() => {
      settledTopsRef.current = { tops: read(), workspace: workspaceId };
    });
    observer.observe(feed);
    return () => observer.disconnect();
  }, [layoutKey, workspaceId]);

  // FLIP: a user action that adds, removes or pushes cards (done, snooze,
  // Undo, the snoozed tray) first records where each card is on screen. After
  // React lays the feed out again, a scrolled feed keeps the topmost card the
  // user could see where it was (the browser's own scroll anchoring is off for
  // this list, as it would land a frame later), then each card that still moved
  // starts from where it was painted and glides to its new slot (transform
  // only). Updates nobody caused here (refetch, a live item) stay static.
  useLayoutEffect(() => {
    const before = pendingCardTopsRef.current;
    if (!before) return;
    pendingCardTopsRef.current = undefined;
    const feed = feedRef.current;
    if (!feed) return;
    const cards = [...feed.querySelectorAll<HTMLElement>("[data-fp-card-id]")];
    const viewport = deckScrollRef.current;
    if (viewport && viewport.scrollTop > 0) {
      const viewportTop = viewport.getBoundingClientRect().top;
      for (const card of cards) {
        const top = before.get(card.dataset.fpCardId ?? "");
        if (top === undefined || top + card.offsetHeight <= viewportTop) continue;
        viewport.scrollTop += card.getBoundingClientRect().top - top;
        break;
      }
    }
    if (prefersReducedMotion()) return;
    for (const card of cards) {
      const top = before.get(card.dataset.fpCardId ?? "");
      if (top === undefined || typeof card.animate !== "function") continue;
      const delta = top - card.getBoundingClientRect().top;
      if (Math.abs(delta) < 0.5) continue;
      card.animate(
        [{ transform: `translateY(${delta}px)` }, { transform: "translateY(0)" }],
        { duration: 220, easing: FP_EASE_OUT }
      );
    }
  });

  // Which Task card is which among the deck's Task cards, for the eager reads.
  const taskCardOrdinals = new Map<string, number>();
  for (const item of deckItems) {
    if (item.task) taskCardOrdinals.set(item.id, taskCardOrdinals.size);
  }

  const renderFeedCard = (item: HomeReviewItem) => {
    const itemDraftValue = getDraftValue(item);
    const isBusy = busyIds.has(item.id);
    const isFocused = activeId === item.id;
    const brand = cardHeaderBrand(item);
    const canOpenSource = Boolean(
      (onOpenSource && (item.task || item.sourceUrl)) || (onOpenUrl && item.sourceUrl)
    );

    // A suggestion's source, a drafted reply's original among them, sits in
    // its header where a Task card keeps its Details: a quiet link where it
    // opens, its name alone where it does not.
    const sourceLink =
      item.body.kind === "draft_reply" ? item.body.draft.originalUrl : undefined;
    const canOpenHeaderSource = Boolean(canOpenSource || (sourceLink && onOpenUrl));
    const showsSourceInHeader =
      !item.task && Boolean(canOpenHeaderSource || item.sourceLabel);
    const sourceName = item.sourceLabel || (isZh ? "来源" : "Source");
    const headerSourceShortName = shortSourceName(sourceName);
    const headerSourceChannel = item.origin?.channel;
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
    const briefHeaderTarget =
      headerSourceChannel || item.origin?.author || headerSourceShortName;
    const itemDraftKey = getDraftKey(item);
    const isOriginalExpanded = expandedOriginalIds.has(item.id);
    const rawTaskProse =
      item.body.kind === "task_action"
        ? item.body.summary || quoteLinesToCleanText(item.body.quote, item.title)
        : "";
    const taskProse = stripDuplicateAuthorPrefix(rawTaskProse, item.origin?.author);
    const isLongTaskProse = taskProse.length > 260;
    const executePromptPreview = buildReviewExecutePrompt(item, {
      editedText: itemDraftValue,
      isZh,
      selectedOption: activeBriefOption,
    });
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
    const primaryButtonLabel =
      item.brief && activeBriefOption
        ? resolveBriefPrimaryLabel(
            item.brief,
            item.origin,
            item.sourceLabel,
            activeBriefOption,
            {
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
            }
          )
        : item.primaryAction.label;
    const primaryButton = (
      <AriaButton
        className="comma-fp-quiet-primary-btn"
        data-testid={`fp-primary-${item.id}`}
        isDisabled={isBusy}
        onPress={() => void handleExecute(item)}
      >
        {primaryButtonLabel}
      </AriaButton>
    );
    const isTaskProseExpanded = expandedTextIds.has(item.id);
    const itemTask = item.task;
    // Lit while what this card staged is still in the composer; without the
    // composer's texts, while it was the last card staged.
    const stagedText = stagedByCard[item.id];
    const markDoneLabel = isZh ? "标记已处理" : "Mark as done";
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
        {/* Subtle Brand-Tinted Top Header Strip (1 icon + 1 clean title, zero chrome clutter) */}
        <header className="comma-fp-feed-card-head" data-brand={brand}>
          <span aria-hidden className="comma-fp-card-icon-badge">
            <DeckItemGlyph item={item} />
          </span>
          <h3 className="comma-fp-feed-card-title" title={item.title}>
            {item.title}
          </h3>
          {item.at ? <DeckItemTime at={item.at} locale={locale} /> : null}
          {itemTask ? (
            <button
              className="comma-fp-card-details-btn"
              data-testid={`fp-details-${item.id}`}
              onClick={(event) => handleOpenItemTask(item, event)}
              type="button"
            >
              {messages.home_review_task_details()}
            </button>
          ) : showsSourceInHeader && canOpenHeaderSource ? (
            // Where a suggestion came from opens from the header, where a
            // Task card keeps its Details.
            <button
              aria-label={
                isZh
                  ? `在 ${headerSourceAccessibleName} 中打开`
                  : `Open in ${headerSourceAccessibleName}`
              }
              className="comma-fp-card-details-btn comma-fp-card-source-btn"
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
              {isBriefCard ? (
                <>
                  {item.origin?.author ? (
                    <OriginAvatar
                      author={item.origin.author}
                      authorAvatarRef={item.origin.authorAvatarRef}
                      compact
                    />
                  ) : null}
                  <span className="comma-fp-card-source-channel">
                    {briefHeaderTarget}
                  </span>
                </>
              ) : (
                <>
                  <span className="comma-fp-card-source-name">
                    {headerSourceShortName}
                  </span>
                  {headerSourceChannel ? (
                    <span className="comma-fp-card-source-channel">
                      {headerSourceChannel}
                    </span>
                  ) : null}
                </>
              )}
              <ArrowUpRightIcon aria-hidden className="comma-fp-card-ref-arrow" />
            </button>
          ) : showsSourceInHeader && item.sourceLabel ? (
            <span
              className="comma-fp-card-source-label"
              title={headerSourceAccessibleName}
            >
              {isBriefCard ? (
                <>
                  {item.origin?.author ? (
                    <OriginAvatar
                      author={item.origin.author}
                      authorAvatarRef={item.origin.authorAvatarRef}
                      compact
                    />
                  ) : null}
                  <span className="comma-fp-card-source-channel">
                    {briefHeaderTarget}
                  </span>
                </>
              ) : (
                <>
                  <span className="comma-fp-card-source-name">
                    {headerSourceShortName}
                  </span>
                  {headerSourceChannel ? (
                    <span className="comma-fp-card-source-channel">
                      {headerSourceChannel}
                    </span>
                  ) : null}
                </>
              )}
            </span>
          ) : null}
        </header>

        {/* Hairline-Divided Content Sections (Zero nested grey boxes) */}
        <div className="comma-fp-feed-card-sections">
          {item.brief && activeBriefOption ? (
            <>
              <div className="comma-fp-card-section comma-fp-brief-context">
                <p
                  className="comma-fp-brief-understanding"
                  data-testid={`fp-brief-understanding-${item.id}`}
                >
                  {item.brief.understanding}
                  {taskProse ? (
                    <button
                      aria-expanded={isOriginalExpanded}
                      className="comma-fp-brief-original-inline"
                      data-expanded={isOriginalExpanded ? "true" : undefined}
                      data-testid={`fp-original-toggle-${item.id}`}
                      onClick={() =>
                        setExpandedOriginalIds((prev) => {
                          const next = new Set(prev);
                          if (next.has(item.id)) next.delete(item.id);
                          else next.add(item.id);
                          return next;
                        })
                      }
                      type="button"
                    >
                      {isOriginalExpanded
                        ? messages.home_review_brief_original_hide()
                        : messages.home_review_brief_original_toggle()}
                    </button>
                  ) : null}
                </p>

                {taskProse && isOriginalExpanded ? (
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
              </div>

              {item.brief.options.length > 1 ||
              activeBriefOption.draft !== undefined ||
              activeBriefOption.label.trim().toLowerCase() !==
                item.title.trim().toLowerCase() ? (
                <div className="comma-fp-card-body-section comma-fp-brief-action">
                  {item.brief.options.length > 1 ? (
                    <div
                      className="comma-fp-brief-options"
                      data-testid={`fp-brief-options-${item.id}`}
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
                            {option.label}
                          </button>
                        );
                      })}
                    </div>
                  ) : null}

                  {activeBriefOption.draft !== undefined ? (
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
                  ) : item.brief.options.length === 1 &&
                    activeBriefOption.label.trim().toLowerCase() !==
                      item.title.trim().toLowerCase() ? (
                    <p className="comma-fp-brief-single-choice">
                      {activeBriefOption.label}
                    </p>
                  ) : null}
                </div>
              ) : null}
            </>
          ) : item.body.kind === "draft_reply" ? (
            <>
              {item.body.draft.recipient ||
              item.body.draft.subject ||
              item.body.draft.channelLabel ? (
                <div className="comma-fp-card-section comma-fp-card-meta-section">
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
                </div>
              ) : null}

              {item.body.draft.contextExcerpt ? (
                <div className="comma-fp-card-section comma-fp-card-context-section">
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

              <div className="comma-fp-card-body-section">
                <span className="comma-fp-card-field-label">
                  {messages.home_review_draft_reply_tag()}
                </span>
                <HomeEditableDraft
                  label={messages.home_review_draft_editor_label()}
                  onChange={(value) =>
                    setEditedDrafts((current) => ({ ...current, [item.id]: value }))
                  }
                  testId={`fp-editor-${item.id}`}
                  value={itemDraftValue ?? item.body.draft.body}
                />
              </div>
            </>
          ) : item.body.kind === "field_diff" ? (
            <>
              <div className="comma-fp-card-section">
                <HomeFieldDiffTable fields={item.body.diff.fields} />
              </div>

              {item.body.diff.commentDraft !== undefined ? (
                <div className="comma-fp-card-body-section">
                  {/* With no comment yet, the add button says it all. */}
                  {(itemDraftValue ?? item.body.diff.commentDraft).trim() ? (
                    <span className="comma-fp-card-field-label">
                      {messages.home_review_comment_label()}
                    </span>
                  ) : null}
                  <HomeEditableDraft
                    label={messages.home_review_comment_label()}
                    onChange={(value) =>
                      setEditedDrafts((current) => ({ ...current, [item.id]: value }))
                    }
                    testId={`fp-editor-${item.id}`}
                    value={itemDraftValue ?? item.body.diff.commentDraft}
                  />
                </div>
              ) : null}
            </>
          ) : item.body.kind === "automation_proposal" ? (
            <>
              <div className="comma-fp-card-section">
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
              </div>
              <div className="comma-fp-card-body-section">
                <span className="comma-fp-card-field-label">
                  {messages.home_review_spec_prompt()}
                </span>
                <p className="comma-fp-card-prose">{item.body.spec.prompt}</p>
              </div>
            </>
          ) : itemTask ? (
            // A Task's card is its result: the summary it came with, else what
            // its Worker wrote, read for the card. Details sit in the header.
            item.body.summary ? (
              <HomeReviewResult
                testId={`fp-task-result-${itemTask.id}`}
                text={item.body.summary}
              />
            ) : (
              renderTaskPreview?.({
                active: !deckCollapsed,
                eager: (taskCardOrdinals.get(item.id) ?? 0) < EAGER_TASK_PREVIEWS,
                item,
                openDetail: () => handleOpenItemTask(item),
                task: itemTask,
              })
            )
          ) : (
            <>
              {taskProse ? (
                <div className="comma-fp-card-body-section">
                  <OriginMeta
                    author={item.origin?.author}
                    authorAvatarRef={item.origin?.authorAvatarRef}
                    relationship={originRelationLabel}
                    relationshipTone={originRelationTone}
                    testId={`fp-origin-${item.id}`}
                    time={originTimeLabel}
                  />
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
                      onClick={() =>
                        setExpandedTextIds((prev) => {
                          const next = new Set(prev);
                          if (next.has(item.id)) next.delete(item.id);
                          else next.add(item.id);
                          return next;
                        })
                      }
                      type="button"
                    >
                      {isTaskProseExpanded
                        ? isZh
                          ? "收起"
                          : "Show less"
                        : isZh
                          ? "展开全文"
                          : "Show more"}
                    </button>
                  ) : null}
                </div>
              ) : null}
            </>
          )}
        </div>

        {/* Quiet Editorial Action Footer: [ Primary ] [ 💬 ] [ 🔔 ] [ ✓ ] */}
        <footer className="comma-fp-card-footer">
          <div className="comma-fp-card-primary-group">
            {item.primaryAction.kind === "start_task" ||
            item.primaryAction.kind === "send_reply" ||
            item.primaryAction.kind === "apply_changes" ? (
              // Show the exact message sent into Router Chat so the button is never a black box.
              <Tooltip
                content={messages.home_review_send_to_comma()}
                supportingText={previewLine(executePromptPreview, 160)}
                placement="top"
              >
                {primaryButton}
              </Tooltip>
            ) : (
              primaryButton
            )}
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
          </div>

          {/* The card's other actions: three icon buttons on a wide card, one
              "More" menu naming them on a narrow one (home-desk.css). */}
          <div
            className="comma-fp-card-secondary-actions"
            data-foldable={isTaskCard ? undefined : "true"}
          >
            {/* Staged into the chat's composer to edit, never sent from here.
                A Task has no prompt to stage: it is talked to in its own
                conversation (Details). */}
            {isTaskCard ? null : (
              <Tooltip content={messages.home_review_edit_in_chat()} placement="top">
                <AriaButton
                  aria-label={messages.home_review_edit_in_chat()}
                  className="comma-fp-quiet-icon-btn"
                  data-active={isStaged ? "true" : undefined}
                  data-testid={`fp-discuss-${item.id}`}
                  onPress={() => handleDiscussInRouter(item)}
                >
                  <ChatBubbleIcon aria-hidden className="size-4" />
                </AriaButton>
              </Tooltip>
            )}

            <MenuTrigger>
              <Tooltip content={messages.home_review_snooze()} placement="top">
                <AriaButton
                  aria-label={messages.home_review_snooze()}
                  className="comma-fp-quiet-icon-btn"
                  data-testid={`fp-snooze-${item.id}`}
                >
                  <BellIcon aria-hidden className="size-4" />
                </AriaButton>
              </Tooltip>
              <MenuPopover placement="bottom start">
                <Menu
                  aria-label={messages.home_review_snooze()}
                  onAction={(key) => {
                    const preset = snoozePresets.find(
                      (candidate) => candidate.id === key
                    );
                    if (preset) handleSnooze(item, preset);
                  }}
                >
                  {snoozePresets.map((preset) => (
                    <MenuItem
                      id={preset.id}
                      key={preset.id}
                      shortcut={
                        <span className="comma-review-snooze-preset-time">
                          {preset.timeText}
                        </span>
                      }
                      textValue={`${preset.label} ${preset.timeText}`}
                    >
                      {preset.label}
                    </MenuItem>
                  ))}
                </Menu>
              </MenuPopover>
            </MenuTrigger>

            {/* A Task is done by its main action; dismissing it would only
                hide it until the next read. */}
            {isTaskCard ? null : (
              <Tooltip content={markDoneLabel} placement="top">
                <AriaButton
                  aria-label={markDoneLabel}
                  className="comma-fp-quiet-icon-btn"
                  data-testid={`fp-dismiss-${item.id}`}
                  onPress={() => handleDismiss(item)}
                >
                  <CheckLargeIcon aria-hidden className="size-4" />
                </AriaButton>
              </Tooltip>
            )}
          </div>

          {isTaskCard ? null : (
            <MenuTrigger>
              <Tooltip content={messages.home_review_more_actions()} placement="top">
                <AriaButton
                  aria-label={messages.home_review_more_actions()}
                  className="comma-fp-quiet-icon-btn comma-fp-card-more"
                  data-active={isStaged ? "true" : undefined}
                  data-testid={`fp-more-${item.id}`}
                >
                  <MoreHorizontalIcon aria-hidden className="size-4" />
                </AriaButton>
              </Tooltip>
              <MenuPopover placement="bottom end">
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
                    const preset = snoozePresets.find(
                      (candidate) => `snooze:${candidate.id}` === key
                    );
                    if (preset) handleSnooze(item, preset);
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
                  {snoozePresets.map((preset) => (
                    <MenuItem
                      icon={<BellIcon />}
                      id={`snooze:${preset.id}`}
                      key={preset.id}
                      shortcut={
                        <span className="comma-review-snooze-preset-time">
                          {preset.timeText}
                        </span>
                      }
                      textValue={`${messages.home_review_snooze()} ${preset.label} ${preset.timeText}`}
                    >
                      {`${messages.home_review_snooze()} · ${preset.label}`}
                    </MenuItem>
                  ))}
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
        </footer>
      </article>
    );
  };

  const deckLabel = isZh ? "待拍板" : "Decisions";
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
      : !briefing || justCleared || briefing.envelope?.snapshot
        ? messages.recommendations_status_cleared()
        : undefined;

  const decisionDeckView = (
    <div className="comma-fp-deck-hemisphere" data-testid="fp-deck-hemisphere">
      <div className="comma-fp-deck-view">
        <header className="comma-fp-deck-header">
          <div className="comma-fp-deck-header-left">
            <h2 className="comma-fp-deck-title">{isZh ? "待拍板" : "To decide"}</h2>
            {/* Cleared, the feed itself says so: the header stays bare. */}
            {deckItems.length > 0 ? (
              <span className="comma-fp-deck-count" data-testid="fp-deck-counter">
                {deckItems.length}
              </span>
            ) : null}
          </div>

          {snoozedEntries.length > 0 ? (
            <button
              aria-expanded={snoozedOpen}
              className="comma-fp-later-link"
              data-active={snoozedOpen ? "true" : undefined}
              data-testid="fp-later-toggle"
              onClick={() => {
                if (snoozedOpen) {
                  captureCardTops();
                  setSnoozedOpen(false);
                  return;
                }
                // The tray opens at the top of the feed: go there, where
                // it fades in, instead of opening out of sight.
                const viewport = deckScrollRef.current;
                if (viewport) viewport.scrollTop = 0;
                captureCardTops();
                setSnoozedOpen(true);
              }}
              type="button"
            >
              <ClockIcon aria-hidden className="size-3.5" />
              <span>
                {messages.home_review_snoozed_count({
                  count: snoozedEntries.length,
                })}
              </span>
            </button>
          ) : null}
          {onRefreshBriefing ? (
            <Tooltip
              content={messages.home_review_refresh_briefing()}
              placement="bottom"
            >
              <AriaButton
                aria-label={messages.home_review_refresh_briefing()}
                className="comma-fp-refresh-btn"
                data-refreshing={
                  isRefreshingBriefing || flushingRefresh ? "true" : undefined
                }
                data-testid="fp-refresh-briefing"
                isDisabled={
                  isRefreshingBriefing || flushingRefresh || refreshBriefingDisabled
                }
                onPress={() => void handleRefreshBriefing()}
              >
                {isRefreshingBriefing || flushingRefresh ? (
                  <LoadingCircleIcon aria-hidden className="motion-safe:animate-spin" />
                ) : (
                  <ReloadIcon aria-hidden />
                )}
              </AriaButton>
            </Tooltip>
          ) : null}
        </header>

        <ScrollArea
          className="comma-fp-deck-scroll"
          contentClassName="comma-fp-deck-scroll-content"
          edgeEffect="mask"
          edgeMask={{ startSize: 12 }}
          orientation="vertical"
          ref={deckScrollRef}
          scrollbarVisibility="scroll"
        >
          {lastCompleted ? (
            <div
              className="comma-fp-settled-banner"
              data-testid="fp-settled-banner"
              key={lastCompleted.id}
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
          ) : null}

          {snoozedOpen && snoozedEntries.length > 0 ? (
            <div className="comma-fp-snoozed-tray" data-testid="fp-snoozed-tray">
              <div className="comma-fp-snoozed-tray-head">
                <span>{isZh ? "稍后处理清单" : "Snoozed for later"}</span>
                <button
                  aria-label={isZh ? "关闭" : "Close"}
                  className="comma-review-icon-btn"
                  onClick={() => {
                    captureCardTops();
                    setSnoozedOpen(false);
                  }}
                  type="button"
                >
                  <XIcon aria-hidden className="size-3.5" />
                </button>
              </div>
              <ul className="comma-review-snoozed-list">
                {snoozedEntries.map((entry) => (
                  <li
                    className="comma-review-snoozed-row"
                    key={`${entry.kind}:${entry.key}`}
                  >
                    <div className="comma-review-snoozed-copy">
                      <span className="comma-review-snoozed-title">{entry.title}</span>
                      <span className="comma-review-snoozed-time">{entry.label}</span>
                    </div>
                    <button
                      className="comma-review-restore-button"
                      onClick={() => {
                        unsnoozeReviewItem(workspaceId, entry.kind, entry.key);
                        captureCardTops();
                        setSnoozedOpen(false);
                      }}
                      type="button"
                    >
                      {messages.home_review_restore()}
                    </button>
                  </li>
                ))}
              </ul>
            </div>
          ) : null}

          {deckItems.length > 0 ? (
            <div className="comma-fp-feed" data-testid="fp-card-feed" ref={setFeedNode}>
              <div aria-hidden className="comma-fp-feed-ghosts" />
              {deckItems.map(renderFeedCard)}
            </div>
          ) : briefing && !justCleared && !briefing.envelope?.snapshot ? (
            // No briefing made yet: the feed's place says what it
            // waits for (an app to read, a run), centred as the
            // cleared note is.
            <div className="comma-fp-deck-empty" data-testid="fp-briefing-empty">
              <RecommendationsNoBriefing
                discovering={briefing.discovering}
                envelope={briefing.envelope}
                isRefreshing={isRefreshingBriefing}
                onConnectApps={onConnectApps}
              />
            </div>
          ) : (
            // Cleared: the feed's own place says so, centred in
            // the rail.
            // Cleared by the reader's own hand, it celebrates as the
            // briefing does (RoutinesCleared): once, then it rests.
            <div className="comma-fp-deck-empty" data-testid="fp-cleared-state">
              <RoutinesCleared
                celebrate={justCleared}
                detail={messages.home_deck_cleared_detail()}
                title={messages.home_deck_cleared_title()}
              />
            </div>
          )}
        </ScrollArea>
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
      triggerRef={deskRef}
    />
  );

  if (!renderRouterChat) {
    return (
      <div
        className="comma-fp-desk"
        ref={setDeskNode}
        data-deck-collapsed="false"
        data-deck-mode={deckMode}
        data-layout="greeting-desk"
        data-onboarding-hold={onboardingOpen ? "true" : undefined}
        data-testid="home-first-principles"
      >
        <div className="comma-fp-greeting-shell" data-testid="home-desk-layout">
          <aside
            aria-label={messages.home_greet_panel()}
            className="comma-fp-greeting-col"
            data-testid="fp-greeting-column"
          >
            {greetingDateLabel ? (
              <p className="comma-fp-greeting-date" data-testid="fp-greeting-date">
                {greetingDateLabel}
              </p>
            ) : null}
            <h1 className="comma-fp-greeting-title" data-testid="fp-greeting-title">
              {greetingTitle}
            </h1>
            {greetingSubtitle ? (
              <p
                className="comma-fp-greeting-subtitle"
                data-testid="fp-greeting-subtitle"
              >
                {greetingSubtitle}
              </p>
            ) : null}
            <HomeDailyReminders
              calendarConnected={calendarConnected}
              discovering={briefing?.discovering}
              envelope={briefing?.envelope}
              items={deckItems}
              onConnectApps={onConnectApps}
              onFocusItem={focusItem}
              onLinkContextMenu={handleDailyLinkContextMenu}
              onOpenTask={onOpenTaskPage}
              onOpenUrl={onOpenUrl}
              tasks={tasks}
              upcomingMeetings={upcomingMeetings}
              upcomingMeetingsError={upcomingMeetingsError}
              upcomingMeetingsLoading={upcomingMeetingsLoading}
            />
          </aside>

          <section aria-label={deckLabel} className="comma-fp-greeting-deck">
            {decisionDeckView}
          </section>
        </div>
        {linkContextMenu}
      </div>
    );
  }

  const routerChat = (
    <HomeRailFoldProvider state={routerChatRailState}>
      {renderRouterChat({
        activeItemId: activeItem?.id,
        deckCollapsed,
        focusItem,
        isEmptyWorkspace: !hasDeckContent,
        onClearStagedContext: () => setStagedContext(undefined),
        onToggleDeck: toggleHomeDeskCollapsed,
        stagedContext,
      })}
    </HomeRailFoldProvider>
  );

  return (
    <HomeRailFoldProvider state={deskRailState}>
      <div
        className="comma-fp-desk"
        ref={setDeskNode}
        data-deck-collapsed={deckCollapsed ? "true" : "false"}
        data-deck-mode={deckMode}
        data-onboarding-hold={onboardingOpen ? "true" : undefined}
        data-testid="home-first-principles"
      >
        <HomeLayout testId="home-desk-layout">
          {/* Always-On Proactive Router Chat, centred once the deck folds */}
          <section
            aria-label={isZh ? "Comma 对话与主动提醒" : "Comma Router Chat"}
            className="comma-home-chat comma-fp-chat-hemisphere"
          >
            <div className="comma-fp-chat-body" data-testid="fp-router-hemisphere">
              {routerChat}
            </div>
          </section>
          <HomeRailCollapseHandle
            controls={DECK_PANEL_ID}
            label={deckLabel}
            name={DECK_RAIL}
          />
          {/* Trailing rail: Scrollable Editorial Card Feed */}
          <HomeRail id={DECK_PANEL_ID} label={deckLabel} name={DECK_RAIL}>
            {decisionDeckView}
          </HomeRail>
        </HomeLayout>
        {linkContextMenu}
      </div>
    </HomeRailFoldProvider>
  );
});
