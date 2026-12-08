import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import type {
  RecommendationEnvelope,
  RecommendationSource,
} from "@comma/recommendation-contract";
import { uiClock } from "@comma/ui/clock";
import { CalendarIcon, LoaderIcon, PlusSmallIcon } from "@comma/ui/components/icons";
import {
  GithubProviderLogo,
  GoogleCalendarProviderLogo,
  LinearProviderLogo,
  normalizeProviderBrandName,
  SlackProviderLogo,
} from "@comma/ui/components/provider-brand-logos";
import { memo, useMemo } from "react";
import { LinkProviderIcon } from "../links/linkPreviewCards";
import type { TaskViewModel } from "../tasks/useWorkspaceTasks";
import type { HomeReviewItem } from "./homeReviewModels";

const MEETINGS_LIMIT = 5;
const TODOS_LIMIT = 5;
const CONNECTED_LOGOS_LIMIT = 5;

const PURE_CALENDAR_APP_IDS = new Set(["googlecalendar", "calendar", "applecalendar"]);

const CALENDAR_CAPABLE_APP_IDS = new Set([
  "googlecalendar",
  "calendar",
  "applecalendar",
  "outlook",
  "microsoftoutlook",
  "feishu",
  "lark",
]);

const CALENDAR_URL_RE =
  /(?:calendar\.google\.com|google\.com\/calendar|outlook\.(?:office|live)\.com\/calendar|meet\.google\.com|zoom\.us\/j\/|teams\.microsoft\.com\/l\/meetup-join|(?:feishu\.cn|larksuite\.com)\/calendar)/i;

export interface HomeDailyMeetingReminder {
  href?: string | undefined;
  id: string;
  meta?: string | undefined;
  reviewItemId?: string | undefined;
  sortMinutes: number;
  source?: RecommendationSource | undefined;
  sourceId?: string | undefined;
  timeLabel?: string | undefined;
  title: string;
}

export interface HomeDailyTodoReminder {
  id: string;
  kind: "workspace_task";
  meta?: string | undefined;
  status: "in_progress";
  task: TaskViewModel;
  title: string;
}

export interface HomeDailyRemindersModel {
  connectedLogoSources: readonly RecommendationSource[];
  connectedSources: readonly RecommendationSource[];
  hasCalendarSource: boolean;
  meetings: readonly HomeDailyMeetingReminder[];
  todos: readonly HomeDailyTodoReminder[];
}

function normalizedAppKey(appId: string | undefined): string {
  if (!appId) return "";
  return (
    normalizeProviderBrandName(appId) ?? appId.toLowerCase().replace(/[^a-z0-9]/g, "")
  );
}

function dedupeSourcesByApp(
  sources: readonly RecommendationSource[]
): RecommendationSource[] {
  const seen = new Set<string>();
  const unique: RecommendationSource[] = [];
  for (const source of sources) {
    const key =
      normalizedAppKey(source.appId) ||
      normalizeDedupKey(source.appName) ||
      source.connectionId;
    if (seen.has(key)) continue;
    seen.add(key);
    unique.push(source);
  }
  return unique;
}

function isPureCalendarSource(source: RecommendationSource | undefined): boolean {
  return PURE_CALENDAR_APP_IDS.has(normalizedAppKey(source?.appId));
}

function isCalendarCapableSource(source: RecommendationSource | undefined): boolean {
  return CALENDAR_CAPABLE_APP_IDS.has(normalizedAppKey(source?.appId));
}

function isCalendarUrl(href: string | undefined): boolean {
  return Boolean(href && CALENDAR_URL_RE.test(href));
}

function resolveSource(
  sources: readonly RecommendationSource[],
  sourceId: string | undefined
): RecommendationSource | undefined {
  if (!sourceId) return undefined;
  const normalizedTarget = normalizedAppKey(sourceId);
  return sources.find(
    (source) =>
      source.connectionId === sourceId ||
      source.appId === sourceId ||
      normalizedAppKey(source.appId) === normalizedTarget
  );
}

function padTwo(value: number): string {
  return value < 10 ? `0${value}` : String(value);
}

function isSameLocalCalendarDay(timestampMs: number, referenceMs: number): boolean {
  const date = new Date(timestampMs);
  const reference = new Date(referenceMs);
  if (Number.isNaN(date.getTime()) || Number.isNaN(reference.getTime())) return false;
  return (
    date.getFullYear() === reference.getFullYear() &&
    date.getMonth() === reference.getMonth() &&
    date.getDate() === reference.getDate()
  );
}

function formatClockFromTimestamp(
  timestampMs: number | undefined,
  locale: string
): { label: string; minutes: number } | undefined {
  if (timestampMs === undefined || !Number.isFinite(timestampMs)) return undefined;
  const date = new Date(timestampMs);
  if (Number.isNaN(date.getTime())) return undefined;
  const minutes = date.getHours() * 60 + date.getMinutes();
  try {
    const label = new Intl.DateTimeFormat(locale, {
      hour: "2-digit",
      minute: "2-digit",
      hour12: false,
    }).format(date);
    return { label, minutes };
  } catch {
    return {
      label: `${padTwo(date.getHours())}:${padTwo(date.getMinutes())}`,
      minutes,
    };
  }
}

function extractClockFromText(
  text: string | undefined
): { label: string; minutes: number } | undefined {
  if (!text) return undefined;

  // Check 12-hour AM/PM forms before 24-hour HH:MM so "3:30 PM" is not
  // consumed by the 24-hour matcher as 03:30.
  const twelveHour = /\b(1[0-2]|0?[1-9])(?::([0-5]\d))?\s*(am|pm)\b/i.exec(text);
  if (twelveHour) {
    let hours = Number.parseInt(twelveHour[1]!, 10) % 12;
    const mins = twelveHour[2] ? Number.parseInt(twelveHour[2], 10) : 0;
    if (twelveHour[3]!.toLowerCase() === "pm") hours += 12;
    return {
      label: `${padTwo(hours)}:${padTwo(mins)}`,
      minutes: hours * 60 + mins,
    };
  }

  const hhmm = /\b([01]?\d|2[0-3]):([0-5]\d)\b/.exec(text);
  if (hhmm) {
    const hours = Number.parseInt(hhmm[1]!, 10);
    const mins = Number.parseInt(hhmm[2]!, 10);
    return {
      label: `${padTwo(hours)}:${padTwo(mins)}`,
      minutes: hours * 60 + mins,
    };
  }

  const zhClock =
    /(上午|早上|中午|下午|晚上)\s*(\d{1,2})\s*[点时](?:(\d{1,2})分?|半)?/.exec(text);
  if (zhClock) {
    const period = zhClock[1]!;
    let hours = Number.parseInt(zhClock[2]!, 10);
    const mins = zhClock[3]
      ? Number.parseInt(zhClock[3], 10)
      : zhClock[0].endsWith("半")
        ? 30
        : 0;
    if ((period === "下午" || period === "晚上") && hours < 12) hours += 12;
    if (period === "中午" && hours < 11) hours += 12;
    if (hours >= 0 && hours <= 23 && mins >= 0 && mins <= 59) {
      return {
        label: `${padTwo(hours)}:${padTwo(mins)}`,
        minutes: hours * 60 + mins,
      };
    }
  }

  return undefined;
}

function normalizeDedupKey(value: string | undefined): string {
  return (value ?? "").trim().toLowerCase().replace(/\s+/g, " ");
}

function shortAppName(name: string | undefined): string | undefined {
  if (!name) return undefined;
  return name.replace(/^Microsoft\s+(?=\S)/, "").trim() || undefined;
}

/**
 * Extracts today's meetings and to-dos from the member's authorized third-party
 * briefing sources (`RecommendationEnvelope`) and live workspace Tasks.
 */
export function buildHomeDailyReminders({
  envelope,
  items,
  locale,
  nowMs = uiClock.now(),
  tasks,
}: {
  envelope?: RecommendationEnvelope | undefined;
  items: readonly HomeReviewItem[];
  locale: string;
  nowMs?: number | undefined;
  tasks?: readonly TaskViewModel[] | undefined;
}): HomeDailyRemindersModel {
  const allSources = envelope?.settings.sources ?? [];
  const connectedSources = allSources.filter((source) => source.enabled);
  const connectedLogoSources = dedupeSourcesByApp(connectedSources);
  const hasCalendarSource = connectedSources.some(isCalendarCapableSource);

  const meetings: HomeDailyMeetingReminder[] = [];
  const seenMeetingKeys = new Set<string>();

  const registerMeeting = (candidate: HomeDailyMeetingReminder): boolean => {
    const urlKey = candidate.href ? `url:${normalizeDedupKey(candidate.href)}` : "";
    const titleKey = `title:${normalizeDedupKey(candidate.title)}`;
    if ((urlKey && seenMeetingKeys.has(urlKey)) || seenMeetingKeys.has(titleKey)) {
      return false;
    }
    if (urlKey) seenMeetingKeys.add(urlKey);
    seenMeetingKeys.add(titleKey);
    meetings.push(candidate);
    return true;
  };

  // 1. Calendar / meeting items inside the briefing cards.
  for (const item of items) {
    const isMeeting =
      isPureCalendarSource(item.source) ||
      isCalendarUrl(item.sourceUrl) ||
      item.origin?.relationship === "invited_you";
    if (!isMeeting) continue;
    const occurredAt = item.origin?.occurredAt;
    if (
      occurredAt !== undefined &&
      Number.isFinite(occurredAt) &&
      !isSameLocalCalendarDay(occurredAt, nowMs)
    ) {
      continue;
    }
    const clock =
      extractClockFromText(item.title) ??
      extractClockFromText(item.origin?.subject) ??
      formatClockFromTimestamp(occurredAt, locale);
    registerMeeting({
      href: item.sourceUrl,
      id: `meeting:${item.id}`,
      meta:
        item.origin?.channel ?? shortAppName(item.source?.appName ?? item.sourceLabel),
      reviewItemId: item.id,
      sortMinutes: clock?.minutes ?? Number.MAX_SAFE_INTEGER,
      source: item.source,
      sourceId: item.sourceId,
      timeLabel: clock?.label,
      title: item.title,
    });
  }

  // 2. Calendar inline-links referenced in the briefing's top-level summary
  // (e.g., "Comma Team's Meeting at 3pm" from Google Calendar / Outlook / Feishu).
  const summaryParts = envelope?.snapshot?.summary ?? [];
  for (let index = 0; index < summaryParts.length; index += 1) {
    const part = summaryParts[index];
    if (!part || part.kind !== "inline-link") continue;
    const source = resolveSource(allSources, part.link.sourceId);
    const isMeeting =
      isPureCalendarSource(source) ||
      isCalendarUrl(part.link.href) ||
      part.link.origin?.relationship === "invited_you";
    if (!isMeeting) continue;
    const occurredAt = part.link.origin?.occurredAt;
    if (
      occurredAt !== undefined &&
      Number.isFinite(occurredAt) &&
      !isSameLocalCalendarDay(occurredAt, nowMs)
    ) {
      continue;
    }
    const nextPart = summaryParts[index + 1];
    const prevPart = summaryParts[index - 1];
    const adjacentAfter =
      nextPart?.kind === "markdown" ? nextPart.text.slice(0, 48) : undefined;
    const adjacentBefore =
      prevPart?.kind === "markdown" ? prevPart.text.slice(-36) : undefined;
    const clock =
      extractClockFromText(adjacentAfter) ??
      extractClockFromText(part.link.label) ??
      extractClockFromText(adjacentBefore) ??
      formatClockFromTimestamp(occurredAt, locale);
    registerMeeting({
      href: part.link.href,
      id: `meeting:summary:${index}:${part.link.label}`,
      meta: part.link.origin?.channel ?? shortAppName(source?.appName),
      sortMinutes: clock?.minutes ?? Number.MAX_SAFE_INTEGER,
      source,
      sourceId: part.link.sourceId,
      timeLabel: clock?.label,
      title: part.link.objective ?? part.link.label,
    });
  }

  meetings.sort((left, right) => left.sortMinutes - right.sortMinutes);
  const boundedMeetings = meetings.slice(0, MEETINGS_LIMIT);

  // 3. Running workspace Tasks (`in_progress` only): strictly disjoint from
  // the right-hand Decision Desk, which owns `needs_review` Tasks and
  // actionable third-party items awaiting your decision.
  const todos: HomeDailyTodoReminder[] = (tasks ?? [])
    .filter((task) => task.statusBucket === "in_progress")
    .toSorted((left, right) => right.updatedAt - left.updatedAt)
    .slice(0, TODOS_LIMIT)
    .map((task) => {
      const meta =
        task.latestAgentText?.trim() || task.lastMessage?.content?.trim() || undefined;
      return {
        id: `todo:task:${task.id}`,
        kind: "workspace_task",
        meta,
        status: "in_progress",
        task,
        title: task.title,
      };
    });

  return {
    connectedLogoSources,
    connectedSources,
    hasCalendarSource,
    meetings: boundedMeetings,
    todos,
  };
}

export interface HomeDailyRemindersProps {
  discovering?: boolean | undefined;
  envelope?: RecommendationEnvelope | undefined;
  items: readonly HomeReviewItem[];
  onConnectApps?: (() => void) | undefined;
  onFocusItem?: ((itemId: string) => void) | undefined;
  onOpenTask?: ((task: TaskViewModel) => void) | undefined;
  onOpenUrl?:
    | ((url: string, options?: { sourceId?: string | undefined }) => void)
    | undefined;
  tasks?: readonly TaskViewModel[] | undefined;
}

export const HomeDailyReminders = memo(function HomeDailyReminders({
  discovering = false,
  envelope,
  items,
  onConnectApps,
  onFocusItem,
  onOpenTask,
  onOpenUrl,
  tasks,
}: HomeDailyRemindersProps) {
  const locale = useCommaLocale();
  const messages = useCommaMessages();

  const model = useMemo(
    () => buildHomeDailyReminders({ envelope, items, locale, tasks }),
    [envelope, items, locale, tasks]
  );

  const hasConnectedApps = model.connectedSources.length > 0;
  const hasAnyReminderContent =
    hasConnectedApps || model.meetings.length > 0 || model.todos.length > 0;

  // Before the first briefing read completes and with no active tasks, stay quiet
  // instead of flashing an un-authorized prompt during cold boot.
  if (!hasAnyReminderContent) {
    if (!envelope || discovering) return null;
    return (
      <section
        aria-label={messages.home_daily_title()}
        className="comma-fp-daily-connect"
        data-testid="fp-daily-reminders-connect"
      >
        <div aria-hidden="true" className="comma-fp-daily-connect-logos">
          <GoogleCalendarProviderLogo className="size-3.5" />
          <LinearProviderLogo className="size-3.5" />
          <SlackProviderLogo className="size-3.5" />
          <GithubProviderLogo className="size-3.5" />
        </div>
        <h2 className="comma-fp-daily-connect-title">
          {messages.home_daily_connect_title()}
        </h2>
        <p className="comma-fp-daily-connect-body">
          {messages.home_daily_connect_body()}
        </p>
        {onConnectApps ? (
          <button
            className="comma-fp-daily-connect-btn"
            data-testid="fp-daily-connect-apps"
            onClick={onConnectApps}
            type="button"
          >
            <PlusSmallIcon aria-hidden className="size-3.5" />
            <span>{messages.home_daily_connect_action()}</span>
          </button>
        ) : null}
      </section>
    );
  }

  const showMeetingsGroup =
    model.meetings.length > 0 || model.hasCalendarSource || Boolean(onConnectApps);

  return (
    <section
      aria-label={messages.home_daily_title()}
      className="comma-fp-daily"
      data-testid="fp-daily-reminders"
    >
      {/* Today's Meetings (personal workspaces with briefing / calendar support) */}
      {showMeetingsGroup ? (
        <div className="comma-fp-daily-group" data-testid="fp-daily-meetings">
          <div className="comma-fp-daily-group-head">
            <span className="comma-fp-daily-group-label">
              {messages.home_daily_meetings()}
            </span>
            {model.meetings.length > 0 ? (
              <span className="comma-fp-daily-group-count">
                {model.meetings.length}
              </span>
            ) : null}
          </div>

          {model.meetings.length > 0 ? (
            <ul className="comma-fp-daily-list">
              {model.meetings.map((meeting) => {
                const interactive = Boolean(
                  (meeting.reviewItemId && onFocusItem) || (meeting.href && onOpenUrl)
                );
                const handleSelect = () => {
                  if (meeting.reviewItemId && onFocusItem) {
                    onFocusItem(meeting.reviewItemId);
                  } else if (meeting.href && onOpenUrl) {
                    onOpenUrl(
                      meeting.href,
                      meeting.sourceId ? { sourceId: meeting.sourceId } : undefined
                    );
                  }
                };
                return (
                  <li className="comma-fp-daily-item" key={meeting.id}>
                    <button
                      className="comma-fp-daily-row"
                      data-testid="fp-daily-meeting-row"
                      disabled={!interactive}
                      onClick={handleSelect}
                      type="button"
                    >
                      {/* One leading glyph column for meetings and to-dos alike,
                          so every title in the column starts on the same axis;
                          the time closes the row, as a calendar's agenda does. */}
                      <span aria-hidden="true" className="comma-fp-daily-glyph">
                        {meeting.source ? (
                          <LinkProviderIcon source={meeting.source} />
                        ) : (
                          <CalendarIcon className="size-3.5" />
                        )}
                      </span>
                      <span className="comma-fp-daily-copy">
                        <span className="comma-fp-daily-row-title">
                          {meeting.title}
                        </span>
                        {meeting.meta ? (
                          <span className="comma-fp-daily-row-meta">
                            {meeting.meta}
                          </span>
                        ) : null}
                      </span>
                      {meeting.timeLabel ? (
                        <span className="comma-fp-daily-time">{meeting.timeLabel}</span>
                      ) : null}
                    </button>
                  </li>
                );
              })}
            </ul>
          ) : model.hasCalendarSource ? (
            <p className="comma-fp-daily-empty">
              {messages.home_daily_meetings_empty()}
            </p>
          ) : onConnectApps ? (
            <button
              className="comma-fp-daily-inline-connect"
              data-testid="fp-daily-connect-calendar"
              onClick={onConnectApps}
              type="button"
            >
              <CalendarIcon aria-hidden className="size-3.5" />
              <span>{messages.home_daily_meetings_connect()}</span>
            </button>
          ) : null}
        </div>
      ) : null}

      {/* In-progress workspace Tasks (disjoint from right-hand Decision Desk) */}
      <div className="comma-fp-daily-group" data-testid="fp-daily-todos">
        <div className="comma-fp-daily-group-head">
          <span className="comma-fp-daily-group-label">
            {messages.home_daily_todos()}
          </span>
          {model.todos.length > 0 ? (
            <span className="comma-fp-daily-group-count">{model.todos.length}</span>
          ) : null}
        </div>

        {model.todos.length > 0 ? (
          <ul className="comma-fp-daily-list">
            {model.todos.map((todo) => {
              const interactive = Boolean(onOpenTask);
              return (
                <li className="comma-fp-daily-item" key={todo.id}>
                  <button
                    className="comma-fp-daily-row"
                    data-status={todo.status}
                    data-testid="fp-daily-todo-row"
                    disabled={!interactive}
                    onClick={() => onOpenTask?.(todo.task)}
                    type="button"
                  >
                    <span
                      aria-hidden="true"
                      className="comma-fp-daily-glyph"
                      data-status={todo.status}
                    >
                      <LoaderIcon className="comma-task-status-spin size-3.5" />
                    </span>
                    <span className="comma-fp-daily-copy">
                      <span className="comma-fp-daily-row-title">{todo.title}</span>
                      {todo.meta ? (
                        <span className="comma-fp-daily-row-meta">{todo.meta}</span>
                      ) : null}
                    </span>
                  </button>
                </li>
              );
            })}
          </ul>
        ) : (
          <p className="comma-fp-daily-empty">{messages.home_daily_todos_empty()}</p>
        )}
      </div>

      {/* Connected third-party apps footer */}
      {onConnectApps ? (
        <div className="comma-fp-daily-footer">
          {hasConnectedApps ? (
            <>
              <div aria-hidden="true" className="comma-fp-daily-footer-logos">
                {model.connectedLogoSources
                  .slice(0, CONNECTED_LOGOS_LIMIT)
                  .map((source) => (
                    <span
                      className="comma-fp-daily-footer-logo"
                      key={source.connectionId}
                      title={source.appName}
                    >
                      <LinkProviderIcon source={source} />
                    </span>
                  ))}
              </div>
              <button
                className="comma-fp-daily-footer-action"
                onClick={onConnectApps}
                type="button"
              >
                {messages.home_daily_sources_manage()}
              </button>
            </>
          ) : (
            <button
              className="comma-fp-daily-footer-action"
              onClick={onConnectApps}
              type="button"
            >
              <PlusSmallIcon aria-hidden className="size-3.5" />
              <span>{messages.home_daily_sources_add()}</span>
            </button>
          )}
        </div>
      ) : null}
    </section>
  );
});
