import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import { uiClock } from "@comma/ui/clock";
import {
  ArrowLeftIcon,
  ArrowRightIcon,
  ArrowUpRightIcon,
  BubbleAlertIcon,
  CalendarRepeatIcon,
  ChatBubbleIcon,
  ChevronDownSmallIcon,
  ChevronTopSmallIcon,
  CircleCheckIcon,
  ClockIcon,
  XIcon,
} from "@comma/ui/components/icons";
import { Menu, MenuItem, MenuPopover, MenuTrigger } from "@comma/ui/components/menu";
import { ScrollArea } from "@comma/ui/components/scroll-area";
import { toast } from "@comma/ui/components/toast";
import { Tooltip } from "@comma/ui/components/tooltip";
import { isReducedMotionEnabled } from "@comma/ui/tokens";
import {
  memo,
  useCallback,
  useEffect,
  useMemo,
  useRef,
  useState,
  type ReactNode,
} from "react";
import { Button as AriaButton } from "react-aria-components";
import { LinkProviderIcon } from "../links/linkPreviewCards";
import { briefingGreeting } from "../recommendations/RecommendationRail";
import { RoutinesCleared } from "../recommendations/RoutinesCleared";
import { SourceContext } from "../recommendations/SourceContext";
import { HomeEditableDraft, HomeReviewProse } from "./HomeReviewContent";
import type { HomeReviewItem } from "./homeReviewModels";
import {
  getSnoozePresets,
  snoozeReviewItem,
  unsnoozeReviewItem,
  useSnoozedReviewItems,
  type ReviewSnoozeEntry,
  type ReviewSnoozePreset,
} from "./reviewSnooze";

export type HomeReviewFilter = "all" | "task" | "routine";

export interface HomeReviewQueueProps {
  greetingName?: string | undefined;
  initialFilter?: HomeReviewFilter | undefined;
  initialFocusId?: string | undefined;
  items: readonly HomeReviewItem[];
  onBack: () => void;
  onDiscuss: (item: HomeReviewItem, editedText?: string) => void;
  onDismiss?: ((item: HomeReviewItem) => Promise<boolean> | void) | undefined;
  onExecute: (item: HomeReviewItem, editedText?: string) => Promise<void> | void;
  onOpenSource?: ((item: HomeReviewItem) => void) | undefined;
  onOpenUrl?: ((url: string) => void) | undefined;
  workspaceId: string;
}

const DEFAULT_INDEX_LIMIT = 6;

interface CompletedRecord {
  summary: string;
}

function ReviewItemGlyph({
  completed,
  item,
}: {
  completed?: boolean | undefined;
  item: HomeReviewItem;
}) {
  if (completed) {
    return (
      <span aria-hidden className="comma-review-glyph comma-review-glyph-done">
        <CircleCheckIcon />
      </span>
    );
  }
  if (item.body.kind === "automation_proposal") {
    return (
      <span aria-hidden className="comma-review-glyph comma-review-glyph-automation">
        <CalendarRepeatIcon />
      </span>
    );
  }
  if (item.kind === "task") {
    return (
      <span aria-hidden className="comma-review-glyph comma-review-glyph-task">
        <BubbleAlertIcon />
      </span>
    );
  }
  return (
    <span aria-hidden className="comma-review-glyph">
      <LinkProviderIcon source={item.source} />
    </span>
  );
}

export const HomeReviewQueue = memo(function HomeReviewQueue({
  greetingName,
  initialFilter = "all",
  initialFocusId,
  items,
  onBack,
  onDiscuss,
  onDismiss,
  onExecute,
  onOpenSource,
  onOpenUrl,
  workspaceId,
}: HomeReviewQueueProps) {
  const messages = useCommaMessages();
  const locale = useCommaLocale();
  const [filter, setFilter] = useState<HomeReviewFilter>(initialFilter);
  const [showAllIndex, setShowAllIndex] = useState(false);
  const [snoozedDrawerOpen, setSnoozedDrawerOpen] = useState(false);
  const [completed, setCompleted] = useState<Record<string, CompletedRecord>>({});
  const [dismissedIds, setDismissedIds] = useState<ReadonlySet<string>>(
    () => new Set()
  );
  const [busyIds, setBusyIds] = useState<ReadonlySet<string>>(() => new Set());
  const [editedDrafts, setEditedDrafts] = useState<Record<string, string>>({});
  const [activeId, setActiveId] = useState<string | undefined>(initialFocusId);

  const snoozedEntries = useSnoozedReviewItems(workspaceId);
  const snoozedKeys = useMemo(() => {
    const map = new Map<string, ReviewSnoozeEntry>();
    for (const entry of snoozedEntries) {
      map.set(`${entry.kind}:${entry.key}`, entry);
    }
    return map;
  }, [snoozedEntries]);

  const visibleItems = useMemo(
    () =>
      items.filter((item) => {
        if (dismissedIds.has(item.id)) return false;
        if (snoozedKeys.has(`${item.kind}:${item.snoozeKey}`)) return false;
        if (filter !== "all" && item.kind !== filter) return false;
        return true;
      }),
    [dismissedIds, filter, items, snoozedKeys]
  );

  const taskCount = useMemo(
    () =>
      items.filter(
        (item) =>
          item.kind === "task" &&
          !dismissedIds.has(item.id) &&
          !snoozedKeys.has(`${item.kind}:${item.snoozeKey}`)
      ).length,
    [dismissedIds, items, snoozedKeys]
  );
  const routineCount = useMemo(
    () =>
      items.filter(
        (item) =>
          item.kind === "routine" &&
          !dismissedIds.has(item.id) &&
          !snoozedKeys.has(`${item.kind}:${item.snoozeKey}`)
      ).length,
    [dismissedIds, items, snoozedKeys]
  );
  const pendingCount = useMemo(
    () => visibleItems.filter((item) => !completed[item.id]).length,
    [completed, visibleItems]
  );

  const effectiveActiveId =
    activeId && visibleItems.some((item) => item.id === activeId)
      ? activeId
      : (visibleItems.find((item) => !completed[item.id])?.id ?? visibleItems[0]?.id);

  const cardRefs = useRef(new Map<string, HTMLElement>());
  const streamViewportRef = useRef<HTMLDivElement | null>(null);
  const scrollLockUntilRef = useRef(0);

  // Sync active index item while the user scrolls through the right-hand card stream.
  useEffect(() => {
    const root = streamViewportRef.current;
    if (
      !root ||
      typeof IntersectionObserver === "undefined" ||
      visibleItems.length === 0
    )
      return undefined;
    const ratios = new Map<string, number>();
    const observer = new IntersectionObserver(
      (entries) => {
        if (uiClock.now() < scrollLockUntilRef.current) return;
        for (const entry of entries) {
          const id = (entry.target as HTMLElement).dataset.reviewId;
          if (!id) continue;
          if (entry.isIntersecting) ratios.set(id, entry.intersectionRatio);
          else ratios.delete(id);
        }
        let bestId: string | undefined;
        let bestRatio = -1;
        for (const item of visibleItems) {
          const ratio = ratios.get(item.id);
          if (ratio !== undefined && ratio > bestRatio) {
            bestRatio = ratio;
            bestId = item.id;
          }
        }
        if (bestId) setActiveId(bestId);
      },
      {
        root,
        rootMargin: "-10% 0px -45% 0px",
        threshold: [0.1, 0.35, 0.65, 0.9],
      }
    );
    for (const item of visibleItems) {
      const node = cardRefs.current.get(item.id);
      if (node) observer.observe(node);
    }
    return () => observer.disconnect();
  }, [visibleItems]);

  // Escape leaves review mode unless a menu/popover or text input handles it first.
  useEffect(() => {
    const handleKeyDown = (event: KeyboardEvent) => {
      if (event.key !== "Escape" || event.defaultPrevented) return;
      if (document.querySelector('[data-slot="menu-popover"]')) return;
      const target = event.target;
      if (target instanceof HTMLTextAreaElement || target instanceof HTMLInputElement) {
        target.blur();
        return;
      }
      event.preventDefault();
      onBack();
    };
    window.addEventListener("keydown", handleKeyDown);
    return () => window.removeEventListener("keydown", handleKeyDown);
  }, [onBack]);

  const scrollToItem = useCallback((id: string) => {
    setActiveId(id);
    const node = cardRefs.current.get(id);
    if (!node) return;
    scrollLockUntilRef.current = uiClock.now() + 450;
    node.scrollIntoView({
      behavior: isReducedMotionEnabled() ? "auto" : "smooth",
      block: "start",
    });
  }, []);

  const getDraftValue = useCallback(
    (item: HomeReviewItem): string | undefined => {
      if (item.id in editedDrafts) return editedDrafts[item.id];
      if (item.body.kind === "draft_reply") return item.body.draft.body;
      if (item.body.kind === "field_diff") return item.body.diff.commentDraft;
      return undefined;
    },
    [editedDrafts]
  );

  const handleDraftChange = useCallback((id: string, value: string) => {
    setEditedDrafts((current) => ({ ...current, [id]: value }));
  }, []);

  const handleDraftReset = useCallback((id: string) => {
    setEditedDrafts((current) => {
      const next = { ...current };
      delete next[id];
      return next;
    });
  }, []);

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

  const handlePrimaryAction = useCallback(
    async (item: HomeReviewItem) => {
      if (busyIds.has(item.id)) return;
      setBusyIds((prev) => new Set([...prev, item.id]));
      try {
        await onExecute(item, getDraftValue(item));
        setCompleted((prev) => ({
          ...prev,
          [item.id]: { summary: doneSummaryFor(item) },
        }));
        // Advance highlight to the next pending item.
        const currentIndex = visibleItems.findIndex(
          (candidate) => candidate.id === item.id
        );
        const nextPending = visibleItems.find(
          (candidate, index) =>
            index > currentIndex && candidate.id !== item.id && !completed[candidate.id]
        );
        if (nextPending) setActiveId(nextPending.id);
      } finally {
        setBusyIds((prev) => {
          const next = new Set(prev);
          next.delete(item.id);
          return next;
        });
      }
    },
    [busyIds, completed, doneSummaryFor, getDraftValue, onExecute, visibleItems]
  );

  const handleUndoComplete = useCallback((id: string) => {
    setCompleted((prev) => {
      if (!(id in prev)) return prev;
      const next = { ...prev };
      delete next[id];
      return next;
    });
    setActiveId(id);
  }, []);

  const handleSnooze = useCallback(
    (item: HomeReviewItem, preset: ReviewSnoozePreset) => {
      snoozeReviewItem({
        key: item.snoozeKey,
        kind: item.kind,
        label: `${preset.label} ${preset.timeText}`,
        title: item.title,
        until: preset.until,
        workspaceId,
      });
      toast.info(
        messages.home_review_snoozed_toast({
          time: `${preset.label} ${preset.timeText}`,
        }),
        { testId: "home-review-snooze-toast" }
      );
    },
    [messages, workspaceId]
  );

  const handleDismiss = useCallback(
    async (item: HomeReviewItem) => {
      setDismissedIds((prev) => new Set([...prev, item.id]));
      if (onDismiss) {
        const result = await onDismiss(item);
        if (result === false) {
          setDismissedIds((prev) => {
            const next = new Set(prev);
            next.delete(item.id);
            return next;
          });
        }
      }
    },
    [onDismiss]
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

  const displayedIndexItems =
    showAllIndex || visibleItems.length <= DEFAULT_INDEX_LIMIT
      ? visibleItems
      : visibleItems.slice(0, DEFAULT_INDEX_LIMIT);

  const showFilterTabs = taskCount > 0 && routineCount > 0;
  const allCleared = visibleItems.length === 0;

  return (
    <div
      aria-label={messages.home_review_queue_open()}
      className="comma-review-queue"
      data-testid="home-review-queue"
    >
      <div className="comma-review-queue-shell">
        <aside
          aria-label={messages.home_review_queue_index_label()}
          className="comma-review-queue-index"
        >
          <div className="comma-review-queue-index-top">
            <button
              className="comma-review-back-button"
              data-testid="home-review-back"
              onClick={onBack}
              type="button"
            >
              <ArrowLeftIcon aria-hidden className="size-4 shrink-0" />
              <span>{messages.home_review_queue_back()}</span>
            </button>
          </div>

          <header className="comma-review-queue-header">
            <h1 className="comma-review-queue-greeting">
              {greetingName
                ? briefingGreeting(messages, greetingName)
                : messages.recommendations_fallback_title()}
            </h1>
            <p className="comma-review-queue-subtitle">
              {pendingCount > 0
                ? messages.home_review_queue_subtitle({ count: pendingCount })
                : messages.recommendations_status_cleared()}
            </p>
          </header>

          {showFilterTabs ? (
            <div
              aria-label={messages.home_review_queue_filter_label()}
              className="comma-review-filter-bar"
              role="tablist"
            >
              {(
                [
                  {
                    id: "all",
                    label: messages.home_review_queue_filter_all(),
                    count: taskCount + routineCount,
                  },
                  {
                    id: "task",
                    label: messages.home_review_queue_filter_tasks(),
                    count: taskCount,
                  },
                  {
                    id: "routine",
                    label: messages.home_review_queue_filter_routines(),
                    count: routineCount,
                  },
                ] as const
              ).map((tab) => (
                <button
                  aria-selected={filter === tab.id}
                  className="comma-review-filter-pill"
                  data-active={filter === tab.id ? "true" : undefined}
                  key={tab.id}
                  onClick={() => setFilter(tab.id)}
                  role="tab"
                  type="button"
                >
                  <span>{tab.label}</span>
                  <span className="comma-review-filter-count">{tab.count}</span>
                </button>
              ))}
            </div>
          ) : null}

          <ScrollArea
            className="comma-review-index-scroll"
            edgeEffect="mask"
            orientation="vertical"
            scrollbarVisibility="scroll"
          >
            <ul
              className="comma-review-index-list"
              data-testid="home-review-index-list"
            >
              {displayedIndexItems.map((item) => {
                const isDone = Boolean(completed[item.id]);
                const isActive = item.id === effectiveActiveId;
                return (
                  <li key={item.id}>
                    <button
                      aria-current={isActive ? "true" : undefined}
                      className="comma-review-index-row"
                      data-active={isActive ? "true" : undefined}
                      data-completed={isDone ? "true" : undefined}
                      data-testid={`home-review-index-${item.id}`}
                      onClick={() => scrollToItem(item.id)}
                      type="button"
                    >
                      <ReviewItemGlyph completed={isDone} item={item} />
                      <span className="comma-review-index-row-title">{item.title}</span>
                    </button>
                  </li>
                );
              })}
            </ul>

            <div className="comma-review-index-footer">
              {visibleItems.length > DEFAULT_INDEX_LIMIT ? (
                <button
                  className="comma-review-index-meta-button"
                  onClick={() => setShowAllIndex((open) => !open)}
                  type="button"
                >
                  {showAllIndex ? (
                    <>
                      <ChevronTopSmallIcon aria-hidden className="size-4" />
                      <span>{messages.home_review_queue_show_less()}</span>
                    </>
                  ) : (
                    <>
                      <ChevronDownSmallIcon aria-hidden className="size-4" />
                      <span>
                        {messages.home_review_queue_show_all({
                          count: visibleItems.length,
                        })}
                      </span>
                    </>
                  )}
                </button>
              ) : null}

              {snoozedEntries.length > 0 ? (
                <button
                  aria-expanded={snoozedDrawerOpen}
                  className="comma-review-index-meta-button"
                  data-testid="home-review-later-toggle"
                  onClick={() => setSnoozedDrawerOpen((open) => !open)}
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
            </div>

            {snoozedDrawerOpen && snoozedEntries.length > 0 ? (
              <ul
                className="comma-review-snoozed-list"
                data-testid="home-review-snoozed-list"
              >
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
                      onClick={() =>
                        unsnoozeReviewItem(workspaceId, entry.kind, entry.key)
                      }
                      type="button"
                    >
                      {messages.home_review_restore()}
                    </button>
                  </li>
                ))}
              </ul>
            ) : null}
          </ScrollArea>
        </aside>

        <div className="comma-review-queue-stream-host" ref={streamViewportRef}>
          <ScrollArea
            className="comma-review-stream-scroll"
            contentClassName="comma-review-stream-content"
            edgeEffect="mask"
            orientation="vertical"
            scrollbarVisibility="scroll"
          >
            {allCleared ? (
              <div className="comma-review-cleared-wrap">
                <RoutinesCleared celebrate={false} />
              </div>
            ) : (
              visibleItems.map((item) => {
                const doneRecord = completed[item.id];
                return (
                  <article
                    className={
                      doneRecord
                        ? "comma-review-card comma-review-card-settled"
                        : "comma-review-card"
                    }
                    data-active={item.id === effectiveActiveId ? "true" : undefined}
                    data-completed={doneRecord ? "true" : undefined}
                    data-review-id={item.id}
                    data-testid={`home-review-card-${item.id}`}
                    key={item.id}
                    ref={(node) => {
                      if (node) cardRefs.current.set(item.id, node);
                      else cardRefs.current.delete(item.id);
                    }}
                  >
                    {doneRecord ? (
                      <div className="comma-review-settled-row">
                        <CircleCheckIcon
                          aria-hidden
                          className="comma-review-settled-icon"
                        />
                        <span className="comma-review-settled-text">
                          {doneRecord.summary}
                        </span>
                        <button
                          className="comma-review-undo-button"
                          onClick={() => handleUndoComplete(item.id)}
                          type="button"
                        >
                          {messages.home_review_undo()}
                        </button>
                      </div>
                    ) : (
                      <HomeReviewCardInner
                        busy={busyIds.has(item.id)}
                        draftValue={getDraftValue(item)}
                        item={item}
                        onDiscuss={() => onDiscuss(item, getDraftValue(item))}
                        onDismiss={() => void handleDismiss(item)}
                        onDraftChange={(value) => handleDraftChange(item.id, value)}
                        onDraftReset={() => handleDraftReset(item.id)}
                        onExecute={() => void handlePrimaryAction(item)}
                        onOpenSource={
                          onOpenSource ? () => onOpenSource(item) : undefined
                        }
                        onOpenUrl={onOpenUrl}
                        onSnooze={(preset) => handleSnooze(item, preset)}
                        snoozePresets={snoozePresets}
                      />
                    )}
                  </article>
                );
              })
            )}
          </ScrollArea>
        </div>
      </div>
    </div>
  );
});

function HomeReviewCardInner({
  busy,
  draftValue,
  item,
  onDiscuss,
  onDismiss,
  onDraftChange,
  onDraftReset,
  onExecute,
  onOpenSource,
  onOpenUrl,
  onSnooze,
  snoozePresets,
}: {
  busy: boolean;
  draftValue: string | undefined;
  item: HomeReviewItem;
  onDiscuss: () => void;
  onDismiss: () => void;
  onDraftChange: (value: string) => void;
  onDraftReset: () => void;
  onExecute: () => void;
  onOpenSource?: (() => void) | undefined;
  onOpenUrl?: ((url: string) => void) | undefined;
  onSnooze: (preset: ReviewSnoozePreset) => void;
  snoozePresets: readonly ReviewSnoozePreset[];
}) {
  const messages = useCommaMessages();
  const proposedText =
    item.body.kind === "draft_reply"
      ? item.body.draft.body
      : item.body.kind === "field_diff"
        ? item.body.diff.commentDraft
        : undefined;
  const edited =
    proposedText !== undefined &&
    draftValue !== undefined &&
    draftValue !== proposedText;

  return (
    <>
      <header className="comma-review-card-head">
        <div className="comma-review-card-head-main">
          <ReviewItemGlyph item={item} />
          <div className="comma-review-card-title-stack">
            <h2 className="comma-review-card-title">{item.title}</h2>
            {item.reason ? (
              <p className="comma-review-card-reason">{item.reason}</p>
            ) : null}
          </div>
        </div>
        <div className="comma-review-card-head-actions">
          {onOpenSource && (item.task || item.sourceUrl) ? (
            <Tooltip content={messages.home_review_open_source()} placement="top">
              <AriaButton
                aria-label={messages.home_review_open_source()}
                className="comma-review-icon-btn"
                onPress={onOpenSource}
              >
                <ArrowUpRightIcon aria-hidden className="size-4" />
              </AriaButton>
            </Tooltip>
          ) : null}
          {/* A Task is done by its main action; dismissing it would only hide
              it until the next read. */}
          {item.kind === "task" ? null : (
            <Tooltip content={messages.home_review_dismiss()} placement="top">
              <AriaButton
                aria-label={messages.home_review_dismiss()}
                className="comma-review-icon-btn"
                onPress={onDismiss}
              >
                <XIcon aria-hidden className="size-4" />
              </AriaButton>
            </Tooltip>
          )}
        </div>
      </header>

      <div className="comma-review-card-body">
        <ReviewCardDomainBody
          draftValue={draftValue}
          item={item}
          onDraftChange={onDraftChange}
          onOpenSource={onOpenSource}
          onOpenUrl={onOpenUrl}
        />
      </div>

      <footer className="comma-review-card-footer">
        <button
          className="comma-review-primary-btn"
          data-testid={`home-review-primary-${item.id}`}
          disabled={busy}
          onClick={onExecute}
          type="button"
        >
          {item.primaryAction.label}
        </button>
        {/* Reworded text goes back to the card's own with one quiet press. */}
        {edited ? (
          <button
            className="comma-fp-card-reset-btn"
            data-testid={`home-review-reset-${item.id}`}
            onClick={onDraftReset}
            type="button"
          >
            {messages.home_review_edit_reset()}
          </button>
        ) : null}

        <div className="comma-review-secondary-actions">
          <MenuTrigger>
            <Tooltip content={messages.home_review_snooze()} placement="top">
              <AriaButton
                aria-label={messages.home_review_snooze()}
                className="comma-review-icon-btn comma-review-footer-icon-btn"
                data-testid={`home-review-snooze-${item.id}`}
              >
                <ClockIcon aria-hidden className="size-4" />
              </AriaButton>
            </Tooltip>
            <MenuPopover placement="bottom start">
              <Menu
                aria-label={messages.home_review_snooze()}
                onAction={(key) => {
                  const preset = snoozePresets.find((entry) => entry.id === key);
                  if (preset) onSnooze(preset);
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

          {/* A Task has no prompt to stage: it is talked to in its own
              conversation. */}
          {item.kind === "task" ? null : (
            <Tooltip content={messages.home_review_discuss()} placement="top">
              <AriaButton
                aria-label={messages.home_review_discuss()}
                className="comma-review-icon-btn comma-review-footer-icon-btn"
                data-testid={`home-review-discuss-${item.id}`}
                onPress={onDiscuss}
              >
                <ChatBubbleIcon aria-hidden className="size-4" />
              </AriaButton>
            </Tooltip>
          )}
        </div>
      </footer>
    </>
  );
}

function ReviewCardDomainBody({
  draftValue,
  item,
  onDraftChange,
  onOpenSource,
  onOpenUrl,
}: {
  draftValue: string | undefined;
  item: HomeReviewItem;
  onDraftChange: (value: string) => void;
  onOpenSource?: (() => void) | undefined;
  onOpenUrl?: ((url: string) => void) | undefined;
}): ReactNode {
  const messages = useCommaMessages();

  if (item.body.kind === "draft_reply") {
    const { draft } = item.body;
    const isMail = Boolean(draft.recipient || draft.subject);
    return (
      <div className="comma-review-draft-surface">
        {isMail ? (
          <div className="comma-review-mail-meta">
            <div className="comma-review-mail-meta-top">
              <span className="comma-review-mail-kind">
                {messages.home_review_draft_reply_tag()}
              </span>
              {draft.originalUrl &&
              ((onOpenSource && draft.originalUrl === item.sourceUrl) || onOpenUrl) ? (
                <button
                  className="comma-review-inline-link"
                  onClick={() => {
                    if (onOpenSource && draft.originalUrl === item.sourceUrl) {
                      onOpenSource();
                      return;
                    }
                    onOpenUrl?.(draft.originalUrl!);
                  }}
                  type="button"
                >
                  <span>{draft.originalLabel ?? messages.home_review_original()}</span>
                  <ArrowUpRightIcon aria-hidden className="size-3.5" />
                </button>
              ) : null}
            </div>
            {draft.recipient ? (
              <div className="comma-review-mail-field">
                <span className="comma-review-mail-field-label">
                  {messages.home_review_field_to()}
                </span>
                <span className="comma-review-mail-field-value">{draft.recipient}</span>
                {draft.cc ? (
                  <span className="comma-review-mail-cc">
                    {messages.home_review_field_cc({ value: draft.cc })}
                  </span>
                ) : null}
              </div>
            ) : null}
            {draft.subject ? (
              <div className="comma-review-mail-subject">{draft.subject}</div>
            ) : null}
          </div>
        ) : (
          <div className="comma-review-thread-meta">
            {draft.channelLabel ? (
              <span className="comma-review-channel-pill">{draft.channelLabel}</span>
            ) : null}
            <span className="comma-review-draft-badge">
              {messages.home_review_draft_not_sent()}
            </span>
          </div>
        )}

        {draft.contextExcerpt ? (
          <blockquote className="comma-review-context-quote">
            {draft.contextSender ? (
              <span className="comma-review-context-sender">{draft.contextSender}</span>
            ) : null}
            <span>{draft.contextExcerpt}</span>
          </blockquote>
        ) : null}

        <HomeEditableDraft
          label={messages.home_review_draft_editor_label()}
          onChange={onDraftChange}
          testId={`home-review-editor-${item.id}`}
          value={draftValue ?? draft.body}
        />
      </div>
    );
  }

  if (item.body.kind === "field_diff") {
    const { diff } = item.body;
    return (
      <div className="comma-review-diff-surface">
        {diff.referenceLabel ? (
          <div className="comma-review-diff-ref">
            <span>{diff.referenceLabel}</span>
            {diff.referenceUrl && onOpenUrl ? (
              <button
                aria-label={messages.home_review_open_source()}
                className="comma-review-inline-link"
                onClick={() => onOpenUrl(diff.referenceUrl!)}
                type="button"
              >
                <ArrowUpRightIcon aria-hidden className="size-3.5" />
              </button>
            ) : null}
          </div>
        ) : null}
        <dl className="comma-review-diff-grid">
          {diff.fields.map((change) => (
            <div className="comma-review-diff-row" key={change.field}>
              <dt className="comma-review-diff-field">{change.field}</dt>
              <dd className="comma-review-diff-values">
                <span className="comma-review-diff-old">{change.from}</span>
                <ArrowRightIcon aria-hidden className="comma-review-diff-arrow" />
                <span className="comma-review-diff-new">{change.to}</span>
              </dd>
            </div>
          ))}
        </dl>
        {diff.commentDraft !== undefined ? (
          <div className="comma-review-diff-comment-wrap">
            {(draftValue ?? diff.commentDraft).trim() ? (
              <span className="comma-review-diff-comment-label">
                {messages.home_review_comment_label()}
              </span>
            ) : null}
            <HomeEditableDraft
              label={messages.home_review_comment_label()}
              onChange={onDraftChange}
              value={draftValue ?? diff.commentDraft}
            />
          </div>
        ) : null}
      </div>
    );
  }

  if (item.body.kind === "automation_proposal") {
    const { spec } = item.body;
    return (
      <dl className="comma-review-spec-grid">
        <div className="comma-review-spec-row">
          <dt>{messages.home_review_spec_name()}</dt>
          <dd className="comma-review-spec-strong">{spec.name}</dd>
        </div>
        {spec.scope ? (
          <div className="comma-review-spec-row">
            <dt>{messages.home_review_spec_scope()}</dt>
            <dd>{spec.scope}</dd>
          </div>
        ) : null}
        <div className="comma-review-spec-row">
          <dt>{messages.home_review_spec_schedule()}</dt>
          <dd>{spec.schedule}</dd>
        </div>
        <div className="comma-review-spec-row">
          <dt>{messages.home_review_spec_prompt()}</dt>
          <dd className="comma-review-spec-prompt">{spec.prompt}</dd>
        </div>
      </dl>
    );
  }

  const { contextMessages, quote, summary } = item.body;
  return (
    <div className="comma-review-task-body">
      {quote && quote.length > 0 ? (
        <blockquote className="comma-review-context-quote">
          <SourceContext lines={quote} onOpenUrl={onOpenUrl ?? (() => undefined)} />
        </blockquote>
      ) : null}
      {contextMessages && contextMessages.length > 0 ? (
        <ul className="comma-review-message-list">
          {contextMessages.map((entry, index) => (
            <li className="comma-review-message-item" key={`${entry.author}-${index}`}>
              <div className="comma-review-message-head">
                <span className="comma-review-message-author">{entry.author}</span>
                {entry.time ? (
                  <span className="comma-review-message-time">{entry.time}</span>
                ) : null}
              </div>
              <p className="comma-review-message-text">{entry.text}</p>
            </li>
          ))}
        </ul>
      ) : null}
      {summary ? (
        item.kind === "task" ? (
          <HomeReviewProse plainClassName="comma-review-summary-copy" text={summary} />
        ) : (
          // A suggestion's excerpt is the source's words: on the quote rail.
          <blockquote className="comma-fp-quote">
            <HomeReviewProse
              plainClassName="comma-review-summary-copy"
              text={summary}
            />
          </blockquote>
        )
      ) : null}
    </div>
  );
}
