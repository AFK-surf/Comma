import { useTopic } from "@comma/core-client";
import type {
  Collaboration,
  TaskRequestContact,
  TaskRequestPerson,
  UpcomingMeetingItem,
  UpcomingMeetingPlatform,
} from "@comma/core/contract";
import {
  meetingExcerpt,
  resolveLocale,
  formatRelativeTime,
  type CommaLocale,
} from "@comma/i18n";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import type {
  RecommendationEnvelope,
  RecommendationSource,
} from "@comma/recommendation-contract";
import { uiClock } from "@comma/ui/clock";
import { Dialog } from "@comma/ui/components/dialog";
import {
  CircleMinusOutlineIcon,
  CircleXIcon,
  NoteTextIcon,
  LoaderIcon,
  MoreHorizontalIcon,
  PeopleGroupIcon,
} from "@comma/ui/components/icons";
import { Menu, MenuItem, MenuPopover, MenuTrigger } from "@comma/ui/components/menu";
import { toast } from "@comma/ui/components/toast";
import { normalizeProviderBrandName } from "@comma/ui/components/provider-brand-logos";
import { taskStatusIcon } from "@comma/ui/components/task-workspace";
import { memo, useCallback, useMemo, useState, type MouseEvent } from "react";
import { Button as AriaButton } from "react-aria-components";
import {
  DynamicUiLinkContext,
  DynamicUiWidget,
} from "../chat/dynamic-ui/DynamicUiWidget";
import { AvatarStack, type Face } from "../people/AvatarStack";
import { useSpaceChromeLook } from "../shell/SpaceChrome";
import type { TaskViewModel } from "../tasks/useWorkspaceTasks";
import { HomeCalendarConnectMenu } from "./HomeCalendarConnectMenu";
import type { HomeReviewItem } from "./homeReviewModels";
import type { WidgetPosterPayload } from "../chat/share-image/renderWidgetPosterCanvas";
import {
  useHomeRefreshingIds,
  type HomeLayoutAdapter,
} from "./spaces/homeLayoutAdapter";
import {
  isMaking,
  type HomeSpaceRecord,
  type HomeWidgetRecord,
} from "./spaces/homeLayoutModel";
import type { HomeWidgetSize } from "./spaces/widgetGrid";
import { HomeSpaces, type HomeSpacesProps } from "./spaces/HomeSpaces";
import type { HomeWidgetView } from "./spaces/HomeWidgetGrid";
import {
  CalendarLogo,
  MeetingsConnectCardFace,
  MeetingDay,
  MeetingDayFace,
  NextMeeting,
  NextMeetingFace,
} from "./HomeMeetingsFace";
import { meetingFaces } from "./meetingFaces";
import { HomeRunningTasks, useRunningTasks } from "./HomeRunningTasks";
import { useReaderHomeLayout } from "./spaces/useReaderHomeLayout";
import { writeWidgetDraft } from "./spaces/widgetDraft";
import { writeWidgetFocus } from "./spaces/widgetFocus";
import { useWidgetComing } from "./spaces/WidgetBeingMade";
import type { SendToComma } from "./spaces/widgetRequest";

// As many as a Large widget has rows for at the widest left side.
const MEETINGS_LIMIT = 14;
const LOOPS_LIMIT = 24;
const COLLABS_LIMIT = 14;
const CLOSED_COLLAB_TASK_STATUSES = new Set([
  "completed",
  "cancelled",
  "archived",
  "deleted",
  "failed",
]);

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
  /** The calendar's own, with when it ends and its room; one read in a briefing has none. */
  occurrence?: UpcomingMeetingItem | undefined;
  /** Who else is in it, where the calendar says. */
  faces?: readonly Face[] | undefined;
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

export interface HomeDailyLoopReminder {
  id: string;
  kind: "workspace_task";
  meta?: string | undefined;
  metaTitle?: string | undefined;
  status: "loops";
  task: TaskViewModel;
  title: string;
}

export interface HomeDailyCollabReminder {
  collaboration?: Collaboration | undefined;
  faces: readonly Face[];
  faceTotal?: number | undefined;
  id: string;
  invited: boolean;
  kind: "hosted_task" | "collaboration";
  meta?: string | undefined;
  sortAt: number;
  status: "invited" | "in_progress" | "needs_review" | "active";
  task?: TaskViewModel | undefined;
  title: string;
}

export interface HomeDeskRemindersModel {
  collaborations: readonly HomeDailyCollabReminder[];
  connectedSources: readonly RecommendationSource[];
  hasCalendarSource: boolean;
  loops: readonly HomeDailyLoopReminder[];
  meetings: readonly HomeDailyMeetingReminder[];
  todos: readonly HomeDailyTodoReminder[];
}

function isCollaborativeTask(task: Pick<TaskViewModel, "together">): boolean {
  return (task.together?.length ?? 0) > 0;
}

function contactDisplayName(
  person: { name?: string | null; email?: string | null } | null | undefined
): string | undefined {
  const name = person?.name?.trim();
  if (name) return name;
  const email = person?.email?.trim();
  if (email) return email;
  return undefined;
}

function normalizedAppKey(appId: string | undefined): string {
  if (!appId) return "";
  return (
    normalizeProviderBrandName(appId) ?? appId.toLowerCase().replace(/[^a-z0-9]/g, "")
  );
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

const UPCOMING_PLATFORM_LABELS: Readonly<Record<UpcomingMeetingPlatform, string>> = {
  google_meet: "Google Meet",
  zoom: "Zoom",
  teams: "Teams",
  lark: "Lark",
};

const UPCOMING_TOOLKIT_NAMES: Readonly<Record<string, string>> = {
  googlecalendar: "Google Calendar",
  outlook: "Outlook",
  feishu: "Feishu",
  lark: "Lark",
};

function syntheticCalendarSource(toolkit: string): RecommendationSource {
  const key = normalizedAppKey(toolkit) || toolkit;
  const appName = UPCOMING_TOOLKIT_NAMES[key] ?? toolkit;
  return {
    appId: key,
    appName,
    connectionId: `calendar:${key}`,
    enabled: true,
    kind: "composio",
    label: appName,
  };
}

/**
 * Extracts today's meetings and to-dos from connected calendars (`upcomingMeetings`),
 * the member's authorized third-party briefing sources (`RecommendationEnvelope`),
 * and live workspace Tasks.
 */
export function buildHomeDeskReminders({
  calendarConnected = false,
  collaborations,
  currentUserId,
  envelope,
  formatInvitedMeta,
  items,
  locale,
  nowMs = uiClock.now(),
  people,
  tasks,
  upcomingMeetings,
  waitingLabel,
}: {
  calendarConnected?: boolean | undefined;
  collaborations?: readonly Collaboration[] | undefined;
  currentUserId?: string | undefined;
  envelope?: RecommendationEnvelope | undefined;
  formatInvitedMeta?: ((host: string) => string) | undefined;
  items: readonly HomeReviewItem[];
  locale: string;
  nowMs?: number | undefined;
  people?: readonly TaskRequestContact[] | undefined;
  tasks?: readonly TaskViewModel[] | undefined;
  upcomingMeetings?: readonly UpcomingMeetingItem[] | undefined;
  waitingLabel?: string | undefined;
}): HomeDeskRemindersModel {
  const allSources = envelope?.settings.sources ?? [];
  const connectedSources = allSources.filter((source) => source.enabled);
  const hasCalendarSource =
    connectedSources.some(isCalendarCapableSource) || Boolean(calendarConnected);

  const meetings: HomeDailyMeetingReminder[] = [];
  const seenBriefingKeys = new Set<string>();
  const seenOccurrenceKeys = new Set<string>();
  const directEventUrlKeys = new Set<string>();
  const directOccurrences: Array<{
    minutes: number;
    roomUrlKey: string;
    titleKey: string;
  }> = [];

  const matchesDirectOccurrence = (
    urlKey: string,
    titleKey: string,
    sortMinutes: number
  ): boolean => {
    // Calendar event detail links uniquely identify the event even when it
    // was rescheduled to a different time or day after the briefing snapshot.
    if (urlKey && directEventUrlKeys.has(urlKey)) return true;
    return directOccurrences.some((occ) => {
      const sameTime =
        sortMinutes === Number.MAX_SAFE_INTEGER || occ.minutes === sortMinutes;
      if (!sameTime) return false;
      return (
        (Boolean(urlKey) && occ.roomUrlKey === urlKey) || occ.titleKey === titleKey
      );
    });
  };

  const registerMeeting = (candidate: HomeDailyMeetingReminder): boolean => {
    const urlKey = candidate.href ? `url:${normalizeDedupKey(candidate.href)}` : "";
    const titleKey = `title:${normalizeDedupKey(candidate.title)}`;
    if (
      matchesDirectOccurrence(urlKey, titleKey, candidate.sortMinutes) ||
      (urlKey && seenBriefingKeys.has(urlKey)) ||
      seenBriefingKeys.has(titleKey)
    ) {
      return false;
    }
    if (urlKey) seenBriefingKeys.add(urlKey);
    seenBriefingKeys.add(titleKey);
    meetings.push(candidate);
    return true;
  };

  // 0. Direct calendar meetings from bound calendar plugins (Google Calendar,
  // Outlook) via the server's `upcomingMeetings` projection. Each occurrence
  // is kept distinct so same-title or shared-room meetings at different times
  // on the same day are never collapsed into one.
  for (const meeting of upcomingMeetings ?? []) {
    if (meeting.htmlLink) {
      directEventUrlKeys.add(`url:${normalizeDedupKey(meeting.htmlLink)}`);
    }
    if (seenOccurrenceKeys.has(meeting.occurrenceKey)) continue;
    const startMs = Date.parse(meeting.startAt);
    if (!Number.isFinite(startMs) || !isSameLocalCalendarDay(startMs, nowMs)) {
      continue;
    }
    seenOccurrenceKeys.add(meeting.occurrenceKey);
    const clock = formatClockFromTimestamp(startMs, locale);
    const targetToolkit = normalizedAppKey(meeting.sourceToolkit);
    const matchingSources = allSources.filter(
      (s) =>
        s.appId === meeting.sourceToolkit || normalizedAppKey(s.appId) === targetToolkit
    );
    const uniqueRealSource =
      matchingSources.length === 1 ? matchingSources[0] : undefined;
    const source =
      uniqueRealSource ??
      matchingSources[0] ??
      syntheticCalendarSource(meeting.sourceToolkit);
    const href = meeting.meetingUrl ?? meeting.htmlLink ?? undefined;
    const platformLabel = meeting.meetingPlatform
      ? UPCOMING_PLATFORM_LABELS[meeting.meetingPlatform]
      : undefined;
    const minutes = clock?.minutes ?? Number.MAX_SAFE_INTEGER;
    directOccurrences.push({
      minutes,
      roomUrlKey: meeting.meetingUrl
        ? `url:${normalizeDedupKey(meeting.meetingUrl)}`
        : "",
      titleKey: `title:${normalizeDedupKey(meeting.title)}`,
    });
    meetings.push({
      faces: meetingFaces(meeting, people),
      href,
      id: `meeting:upcoming:${meeting.occurrenceKey}`,
      meta: platformLabel ?? shortAppName(source.appName),
      occurrence: meeting,
      sortMinutes: minutes,
      source,
      // Only attach a real sourceId when it uniquely identifies the calendar
      // account; when 0 or multiple accounts exist, omit it so link preview
      // resolves the unique match by URL instead of querying the wrong account.
      sourceId: uniqueRealSource?.connectionId,
      timeLabel: clock?.label,
      title: meeting.title,
    });
  }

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

  // 3. Running workspace Tasks (`in_progress` only, non-collaborative): strictly
  // disjoint from the right-hand Decision Desk (`needs_review`) and Collaborations.
  const todos: HomeDailyTodoReminder[] = (tasks ?? [])
    .filter((task) => task.statusBucket === "in_progress" && !isCollaborativeTask(task))
    .toSorted((left, right) => right.updatedAt - left.updatedAt)
    .map((task) => {
      const meta =
        meetingExcerpt(
          task.latestAgentText?.trim() || task.lastMessage?.content,
          resolveLocale([locale])
        ) || undefined;
      return {
        id: `todo:task:${task.id}`,
        kind: "workspace_task",
        meta,
        status: "in_progress",
        task,
        title: task.title,
      };
    });

  // 4. Scheduled and event-triggered Loop Tasks (`loops` bucket, non-collaborative):
  // disjoint from one-shot `in_progress` Tasks, Collaborations, and Decision Desk.
  const loops: HomeDailyLoopReminder[] = (tasks ?? [])
    .filter((task) => task.statusBucket === "loops" && !isCollaborativeTask(task))
    .toSorted((left, right) => right.updatedAt - left.updatedAt)
    .slice(0, LOOPS_LIMIT)
    .map((task) => {
      const meta =
        task.loopStop?.text ||
        task.loopStanding?.text ||
        meetingExcerpt(
          task.latestAgentText?.trim() || task.lastMessage?.content,
          resolveLocale([locale])
        ) ||
        undefined;
      const metaTitle = task.loopStop ? undefined : task.loopStanding?.title;
      return {
        id: `loop:task:${task.id}`,
        kind: "workspace_task",
        meta,
        ...(metaTitle ? { metaTitle } : {}),
        status: "loops",
        task,
        title: task.title,
      };
    });

  // 5. People Collaborations: active collaborative Tasks hosted in this workspace
  // plus active/invited collaborations hosted by others (`collaborations` topic).
  const peopleById = new Map<string, TaskRequestContact>();
  for (const person of people ?? []) {
    peopleById.set(person.id, person);
  }
  const collabFaceOf = (
    person: TaskRequestPerson,
    collaboration: Collaboration
  ): Face => {
    const contact = peopleById.get(person.id);
    const avatar =
      contact?.avatar ??
      (person.avatar_id
        ? {
            group: collaboration.task.group_id,
            revision: person.avatar_id,
            source: "collaboration-avatar" as const,
            task: collaboration.task.id,
            user: person.id,
          }
        : null);
    return {
      avatar,
      email: person.email ?? contact?.email ?? null,
      id: person.id,
      name: person.name ?? contact?.name ?? null,
    };
  };
  const collabPeopleById = new Map<string, Face>();
  // A later collaboration may carry the photo or name an earlier one lacked.
  const rememberCollabFace = (person: TaskRequestPerson, item: Collaboration) => {
    const next = collabFaceOf(person, item);
    const prev = collabPeopleById.get(person.id);
    collabPeopleById.set(
      person.id,
      prev
        ? {
            avatar: prev.avatar ?? next.avatar,
            email: prev.email ?? next.email,
            id: prev.id,
            name: prev.name ?? next.name,
          }
        : next
    );
  };
  for (const item of collaborations ?? []) {
    if (item.host) rememberCollabFace(item.host, item);
    for (const member of item.members) {
      if (member.person) rememberCollabFace(member.person, item);
    }
  }
  const seenCollabTaskIds = new Set<string>();
  const collabItems: HomeDailyCollabReminder[] = [];

  for (const task of tasks ?? []) {
    if (!isCollaborativeTask(task)) continue;
    if (
      task.statusBucket === "done" ||
      task.statusBucket === "cancelled" ||
      task.statusBucket === "archived"
    ) {
      continue;
    }
    seenCollabTaskIds.add(task.conversationId);
    const seenIds = new Set<string>();
    const names: string[] = [];
    const faces: Face[] = [];
    let skippedSelf = false;
    for (const id of task.together ?? []) {
      if (!id || seenIds.has(id)) continue;
      if (id === currentUserId) {
        skippedSelf = true;
        continue;
      }
      seenIds.add(id);
      const contact = peopleById.get(id);
      const fallback = collabPeopleById.get(id);
      const name = contact?.name ?? fallback?.name ?? null;
      const email = contact?.email ?? fallback?.email ?? null;
      const avatar = contact?.avatar ?? fallback?.avatar ?? null;
      const label = contactDisplayName({ email, name });
      if (label) names.push(label);
      faces.push({ avatar, email, id, name });
    }
    const meta =
      names.length > 0
        ? names.join(", ")
        : meetingExcerpt(
            task.latestAgentText?.trim() || task.lastMessage?.content,
            resolveLocale([locale])
          ) || undefined;
    const otherCount =
      task.togetherCount !== undefined
        ? skippedSelf
          ? Math.max(0, task.togetherCount - 1)
          : task.togetherCount
        : undefined;
    const faceTotal =
      faces.length > 0 && otherCount !== undefined && otherCount > faces.length
        ? otherCount
        : undefined;
    const status: HomeDailyCollabReminder["status"] =
      task.statusBucket === "in_progress"
        ? "in_progress"
        : task.statusBucket === "needs_review"
          ? "needs_review"
          : "active";
    collabItems.push({
      faces,
      ...(faceTotal !== undefined ? { faceTotal } : {}),
      id: `collab:host:${task.conversationId}`,
      invited: false,
      kind: "hosted_task",
      meta,
      sortAt: task.updatedAt,
      status,
      task,
      title: task.title,
    });
  }

  for (const item of collaborations ?? []) {
    if (item.task_status && CLOSED_COLLAB_TASK_STATUSES.has(item.task_status)) continue;
    if (seenCollabTaskIds.has(item.task.id)) continue;
    seenCollabTaskIds.add(item.task.id);
    const invited = item.status === "invited";
    const hostName =
      contactDisplayName(item.host) ??
      (item.host?.id ? contactDisplayName(peopleById.get(item.host.id)) : undefined);
    const seenIds = new Set<string>();
    const names: string[] = [];
    const faces: Face[] = [];
    if (item.host && item.host.id !== currentUserId) {
      seenIds.add(item.host.id);
      if (hostName) names.push(hostName);
      faces.push(collabFaceOf(item.host, item));
    }
    for (const [memberIndex, member] of item.members.entries()) {
      const included = invited
        ? member.status === "active" || member.status === "invited"
        : member.status === "active";
      if (!included) continue;
      const memberId = member.person?.id;
      if (memberId && (memberId === currentUserId || seenIds.has(memberId))) continue;
      if (memberId) seenIds.add(memberId);
      const label =
        contactDisplayName(member.person) ??
        (memberId ? contactDisplayName(peopleById.get(memberId)) : undefined) ??
        member.guest_name?.trim() ??
        member.invited_email?.trim() ??
        undefined;
      if (label) names.push(label);
      if (member.person) {
        faces.push(collabFaceOf(member.person, item));
      } else if (label) {
        faces.push({
          avatar: null,
          email: member.invited_email?.trim() || null,
          id: `guest:${member.id ?? memberIndex}:${label}`,
          name: member.guest_name?.trim() || null,
        });
      }
    }
    const meta = invited
      ? hostName
        ? formatInvitedMeta
          ? formatInvitedMeta(hostName)
          : `${hostName} invited you`
        : waitingLabel
      : names.length > 0
        ? names.join(", ")
        : undefined;
    collabItems.push({
      collaboration: item,
      faces,
      id: `collab:member:${item.id}`,
      invited,
      kind: "collaboration",
      meta,
      sortAt: (item.invited_at ?? 0) * 1000,
      status: invited ? "invited" : "active",
      title: item.title,
    });
  }

  collabItems.sort((left, right) => {
    if (left.invited !== right.invited) return left.invited ? -1 : 1;
    return right.sortAt - left.sortAt;
  });
  const boundedCollaborations = collabItems.slice(0, COLLABS_LIMIT);

  return {
    collaborations: boundedCollaborations,
    connectedSources,
    hasCalendarSource,
    loops,
    meetings: boundedMeetings,
    todos,
  };
}

export interface HomeDeskRemindersProps {
  calendarConnected?: boolean | undefined;
  collaborations?: readonly Collaboration[] | undefined;
  currentUserId?: string | undefined;
  discovering?: boolean | undefined;
  envelope?: RecommendationEnvelope | undefined;
  items: readonly HomeReviewItem[];
  onCloseCollaboration?:
    | ((task: TaskViewModel) => Promise<boolean> | boolean | void)
    | undefined;
  onConnectApps?: (() => void) | undefined;
  onFocusItem?: ((itemId: string) => void) | undefined;
  onLeaveCollaboration?:
    | ((collaboration: Collaboration) => Promise<boolean> | boolean | void)
    | undefined;
  onLinkContextMenu?:
    | ((
        event: MouseEvent<HTMLElement>,
        url: string,
        options?: { sourceId?: string | undefined }
      ) => void)
    | undefined;
  onOpenCollaboration?: ((collaboration: Collaboration) => void) | undefined;
  onOpenTask?: ((task: TaskViewModel) => void) | undefined;
  /** The Tasks page, for the running ones not shown here. */
  onOpenTasks?: (() => void) | undefined;
  onOpenUrl?:
    | ((url: string, options?: { sourceId?: string | undefined }) => void)
    | undefined;
  people?: readonly TaskRequestContact[] | undefined;
  peopleEnabled?: boolean | undefined;
  tasks?: readonly TaskViewModel[] | undefined;
  upcomingMeetings?: readonly UpcomingMeetingItem[] | undefined;
  upcomingMeetingsError?: boolean | undefined;
  upcomingMeetingsLoading?: boolean | undefined;
  /** Where the calendar connect menu installs the calendar plugin picked. */
  workspaceId?: string | undefined;
  /** The date, the greeting and what waits on the reader, over the widgets. */
  head?: Pick<HomeSpacesProps, "active" | "date" | "decide" | "greeting"> | undefined;
  /** Who keeps the reader's Spaces and widgets; the workspace's store without it. */
  layout?: HomeLayoutAdapter | undefined;
  /** Sends a sentence to Comma as it reads. */
  onAsk?: SendToComma | undefined;
  /** Opens a widget's own page beside the chat. */
  onOpenWidget?: ((widget: HomeWidgetRecord) => void) | undefined;
}

const defaultHead: NonNullable<HomeDeskRemindersProps["head"]> = {
  active: false,
  date: "",
  decide: {
    label: "",
    title: "",
    open: false,
    view: null,
    onOpen: undefined,
    onClose: () => {},
  },
  greeting: "",
};

export const HomeDeskReminders = memo(function HomeDeskReminders({
  calendarConnected = false,
  collaborations,
  currentUserId,
  discovering: _discovering = false,
  envelope,
  items,
  onCloseCollaboration,
  onConnectApps,
  onFocusItem,
  onLeaveCollaboration,
  onLinkContextMenu,
  onOpenCollaboration,
  onOpenTask,
  onOpenTasks,
  onOpenUrl,
  people,
  tasks,
  upcomingMeetings,
  upcomingMeetingsError = false,
  upcomingMeetingsLoading = false,
  head = defaultHead,
  layout,
  onAsk,
  onOpenWidget,
  workspaceId,
}: HomeDeskRemindersProps) {
  const own = useReaderHomeLayout(workspaceId, currentUserId);
  const homeLayout = layout ?? own.layout;
  const locale = useCommaLocale();
  const messages = useCommaMessages();
  const [leavingIds, setLeavingIds] = useState<ReadonlySet<string>>(() => new Set());
  const [closingIds, setClosingIds] = useState<ReadonlySet<string>>(() => new Set());

  const visibleCollaborations = useMemo(
    () =>
      leavingIds.size > 0
        ? collaborations?.filter((item) => !leavingIds.has(item.id))
        : collaborations,
    [collaborations, leavingIds]
  );

  const visibleTasks = useMemo(
    () =>
      closingIds.size > 0
        ? tasks?.filter((task) => !closingIds.has(task.conversationId))
        : tasks,
    [tasks, closingIds]
  );

  const handleCloseCollaboration = useCallback(
    (task: TaskViewModel) => {
      if (!onCloseCollaboration) return;
      setClosingIds((prev) => {
        const next = new Set(prev);
        next.add(task.conversationId);
        return next;
      });
      const clearClosing = () => {
        setClosingIds((prev) => {
          if (!prev.has(task.conversationId)) return prev;
          const next = new Set(prev);
          next.delete(task.conversationId);
          return next;
        });
      };
      void Promise.resolve(onCloseCollaboration(task)).then(clearClosing, clearClosing);
    },
    [onCloseCollaboration]
  );

  const handleLeaveCollaboration = useCallback(
    (collaboration: Collaboration) => {
      if (!onLeaveCollaboration) return;
      setLeavingIds((prev) => {
        const next = new Set(prev);
        next.add(collaboration.id);
        return next;
      });
      const clearLeaving = () => {
        setLeavingIds((prev) => {
          if (!prev.has(collaboration.id)) return prev;
          const next = new Set(prev);
          next.delete(collaboration.id);
          return next;
        });
      };
      void Promise.resolve(onLeaveCollaboration(collaboration)).then(
        clearLeaving,
        clearLeaving
      );
    },
    [onLeaveCollaboration]
  );

  const model = useMemo(
    () =>
      buildHomeDeskReminders({
        calendarConnected,
        collaborations: visibleCollaborations,
        currentUserId,
        envelope,
        formatInvitedMeta: (host) => messages.collab_guest_invited_title({ host }),
        items,
        locale,
        people,
        tasks: visibleTasks,
        upcomingMeetings,
        waitingLabel: messages.people_tasks_waiting(),
      }),
    [
      calendarConnected,
      visibleCollaborations,
      currentUserId,
      envelope,
      items,
      locale,
      messages,
      people,
      visibleTasks,
      upcomingMeetings,
    ]
  );

  const meetingsSettled = !upcomingMeetingsLoading && !upcomingMeetingsError;

  const loops = useMemo(
    () =>
      model.loops.map(({ task }) => ({
        id: task.conversationId,
        scheduled: task.loop?.cadence?.events === undefined,
      })),
    [model.loops]
  );

  const viewOf = useCallback(
    (widget: HomeWidgetRecord): HomeWidgetView | undefined => {
      const { ui } = widget;
      // A Loop's own page says more than its last words, and stays when it ends.
      if (ui) {
        const title = widget.title ?? messages.home_widget_menu();
        return {
          title,
          open:
            widget.size === "large"
              ? undefined
              : onOpenWidget && (() => onOpenWidget(widget)),
          updatedAt: widget.pageAt,
          renderBody: (size) =>
            workspaceId ? (
              <DynamicUiLinkContext.Provider value={onOpenUrl}>
                <WidgetPage
                  answers={widget.answers}
                  homeLayout={homeLayout}
                  id={widget.id}
                  onAnswers={(answers) => homeLayout.keepAnswers(widget.id, answers)}
                  onExpand={onOpenWidget && (() => onOpenWidget(widget))}
                  onPrompt={(words) => {
                    writeWidgetDraft(`${own.key}:${widget.id}`, { text: words });
                    writeWidgetFocus(own.key, { kind: "reply", title, widget });
                  }}
                  onRefresh={
                    homeLayout.refreshWidget &&
                    !isMaking(widget) &&
                    widget.kind !== "builtin"
                      ? () => {
                          if (homeLayout.refreshingIds?.().has(widget.id)) return;
                          void homeLayout.refreshWidget?.(widget.id).catch(() => {
                            toast.error(messages.chat_failed(), {
                              id: "home-widget-refresh",
                            });
                          });
                        }
                      : undefined
                  }
                  size={size}
                  ui={ui}
                  workspaceId={workspaceId}
                />
              </DynamicUiLinkContext.Provider>
            ) : (
              <p className="comma-widget-text">{ui.part.summary}</p>
            ),
        };
      }
      if (widget.loopId !== undefined) {
        const loop = model.loops.find(
          ({ task }) => task.conversationId === widget.loopId
        );
        return (
          loop && {
            title: loop.title,
            icon: taskStatusIcon(loop.status, {
              loopStanding: loop.task.loopStanding,
              loopStop: loop.task.loopStop,
              spins: false,
            }),
            open: onOpenTask && (() => onOpenTask(loop.task)),
            updatedAt: loop.task.loop?.lastWakeAt,
            renderBody: () => <LoopFace loop={loop} />,
            testId: "fp-daily-loop",
          }
        );
      }
      switch (widget.builtin) {
        case "meetings": {
          const { meetings } = model;
          const connect =
            meetings.length === 0 && !model.hasCalendarSource
              ? onConnectApps
              : undefined;
          if (meetings.length === 0 && !connect && !(widget.kept && meetingsSettled))
            return undefined;
          return {
            title: messages.home_daily_meetings(),
            icon: (
              <CalendarLogo
                app={
                  meetings.find(({ occurrence }) => occurrence)?.occurrence
                    ?.sourceToolkit ??
                  model.connectedSources.find(isCalendarCapableSource)?.appId
                }
              />
            ),
            count: meetings.length,
            // Unconnected card is whole-card clickable; connected small card is full-bleed.
            bare: connect ? true : meetings.length > 0 ? "small" : undefined,
            testId: "fp-daily-meetings",
            renderBody: (size) =>
              connect ? (
                workspaceId ? (
                  <HomeCalendarConnectMenu
                    className="comma-meetings-connect-card"
                    workspaceId={workspaceId}
                  >
                    <MeetingsConnectCardFace
                      headerIcon={<CalendarLogo app={undefined} />}
                      size={size}
                    />
                  </HomeCalendarConnectMenu>
                ) : (
                  <button
                    aria-label={messages.home_daily_meetings_connect()}
                    className="comma-meetings-connect-card"
                    data-testid="fp-daily-connect-calendar"
                    onClick={connect}
                    type="button"
                  >
                    <MeetingsConnectCardFace
                      headerIcon={<CalendarLogo app={undefined} />}
                      size={size}
                    />
                  </button>
                )
              ) : meetings.length === 0 ? (
                <p className="comma-widget-caption">
                  {messages.home_widget_no_meetings()}
                </p>
              ) : size === "small" ? (
                <NextMeeting
                  actions={{ onFocusItem, onLinkContextMenu, onOpenUrl }}
                  meetings={meetings}
                />
              ) : (
                <MeetingDay
                  actions={{ onFocusItem, onLinkContextMenu, onOpenUrl }}
                  compact={size === "medium"}
                  meetings={meetings}
                />
              ),
          };
        }
        case "collabs": {
          const collabs = model.collaborations;
          if (collabs.length === 0 && !widget.kept) return undefined;
          return {
            title: messages.home_daily_collabs(),
            icon: <PeopleGroupIcon />,
            count: collabs.length,
            testId: "fp-daily-collabs",
            renderBody: (size, rows) =>
              collabs.length === 0 ? (
                <p className="comma-widget-caption">
                  {messages.home_widget_no_collabs()}
                </p>
              ) : size === "small" ? (
                <Glance caption={collabs[0]!.title} value={String(collabs.length)} />
              ) : (
                <ul className="comma-fp-daily-list">
                  {collabs
                    .slice(0, size === "medium" ? Math.min(rows, 2) : rows)
                    .map((collab) => (
                      <HomeDailyCollabRow
                        collab={collab}
                        key={collab.id}
                        onCloseCollaboration={
                          onCloseCollaboration ? handleCloseCollaboration : undefined
                        }
                        onLeaveCollaboration={
                          onLeaveCollaboration ? handleLeaveCollaboration : undefined
                        }
                        onOpenCollaboration={onOpenCollaboration}
                        onOpenTask={onOpenTask}
                      />
                    ))}
                </ul>
              ),
          };
        }
        case undefined:
          return undefined;
      }
    },
    [
      handleCloseCollaboration,
      handleLeaveCollaboration,
      homeLayout,
      meetingsSettled,
      messages,
      model,
      onCloseCollaboration,
      onConnectApps,
      onFocusItem,
      onLeaveCollaboration,
      onLinkContextMenu,
      onOpenCollaboration,
      onOpenTask,
      onOpenUrl,
      onOpenWidget,
      own.key,
      workspaceId,
    ]
  );

  const running = useRunningTasks(
    useMemo(() => model.todos.map((todo) => todo.task), [model.todos])
  );

  const sharePayloadOf = useCallback(
    (widget: HomeWidgetRecord, space: HomeSpaceRecord | undefined) =>
      buildWidgetPosterPayload({
        locale,
        messages,
        model,
        nowMs: uiClock.now(),
        space,
        widget,
      }),
    [locale, messages, model]
  );

  return (
    <HomeSpaces
      {...head}
      draftKey={own.key}
      layout={homeLayout}
      loops={loops}
      onAsk={onAsk}
      strip={
        running.length > 0 ? (
          <HomeRunningTasks
            onOpenAll={onOpenTasks}
            onOpenTask={onOpenTask}
            running={running}
          />
        ) : null
      }
      sharePayloadOf={sharePayloadOf}
      viewOf={viewOf}
    />
  );
});

/** The page Comma made. The card keeps its skeleton until it is read. */
function WidgetPage({
  answers,
  homeLayout,
  id,
  onAnswers,
  onExpand,
  onPrompt,
  onRefresh,
  size,
  ui: { groupId, part, payload },
  workspaceId,
}: {
  answers: HomeWidgetRecord["answers"];
  homeLayout: HomeLayoutAdapter;
  id: string;
  onAnswers: (answers: NonNullable<HomeWidgetRecord["answers"]>) => void;
  onExpand: (() => void) | undefined;
  onPrompt?: ((words: string) => void) | undefined;
  onRefresh?: (() => void) | undefined;
  size: HomeWidgetSize;
  ui: NonNullable<HomeWidgetRecord["ui"]>;
  workspaceId: string;
}) {
  const { hue } = useSpaceChromeLook();
  const refreshingIds = useHomeRefreshingIds(homeLayout);
  const refreshing = refreshingIds.has(id);
  // The widget's own read (DynamicUiWidget); the two share it.
  const { value, error } = useTopic(
    payload
      ? null
      : {
          topic: "dynamicUi",
          group: groupId,
          conversation: part.conversationId,
          message: part.messageId,
          index: String(part.attachmentIndex),
          read: "0",
        }
  );
  useWidgetComing(
    !payload && !error && (value === undefined || value.status === "loading")
  );
  return (
    <DynamicUiWidget
      answers={answers}
      content={payload}
      groupId={groupId}
      live
      onAnswers={onAnswers}
      part={part}
      size={size}
      stateId={id}
      themed={hue !== undefined}
      workspaceId={workspaceId}
      {...(onExpand ? { onExpand } : {})}
      {...(onPrompt ? { onPrompt } : {})}
      {...(onRefresh ? { onRefresh, refreshing } : {})}
    />
  );
}

/** Builds a pure deterministic poster payload for Share as Image on any ready Home widget. */
export function buildWidgetPosterPayload({
  locale,
  messages,
  model,
  nowMs,
  space,
  widget,
}: {
  locale: CommaLocale;
  messages: ReturnType<typeof useCommaMessages>;
  model: HomeDeskRemindersModel;
  nowMs: number;
  space?: HomeSpaceRecord | undefined;
  widget: HomeWidgetRecord;
}): WidgetPosterPayload | undefined {
  const spaceName = space && !space.isDefault ? space.name : undefined;
  if (widget.ui?.payload) {
    return {
      id: widget.id,
      kind: "declarative",
      title: widget.title?.trim() || messages.home_widget_menu(),
      size: widget.size,
      spaceName,
      theme: space?.theme,
      declarative: {
        payload: widget.ui.payload,
        answers: widget.answers,
      },
    };
  }
  if (widget.loopId !== undefined) {
    const loop = model.loops.find(
      ({ task: item }) => item.conversationId === widget.loopId
    );
    if (!loop) return undefined;
    const { latestAgentText, loop: standing, loopStanding, loopStop } = loop.task;
    const summary =
      meetingExcerpt(
        latestAgentText?.trim() || loop.task.lastMessage?.content,
        locale
      ) || messages.home_widget_loop_waiting();
    const checked = standing?.lastWakeAt;
    const statusText = loopStop
      ? loopStop.text
      : checked !== undefined
        ? messages.home_widget_loop_checked({
            time: formatRelativeTime(checked, locale, nowMs),
          })
        : (loopStanding?.text ?? "");
    return {
      id: widget.id,
      kind: "loop",
      title: loop.title,
      size: widget.size,
      spaceName,
      theme: space?.theme,
      loop: {
        summary,
        statusText,
        failed: loopStop?.failed,
      },
    };
  }
  if (widget.builtin === "meetings") {
    return {
      id: widget.id,
      kind: "meetings",
      title: messages.home_daily_meetings(),
      size: widget.size,
      spaceName,
      theme: space?.theme,
      meetings: {
        items: model.meetings.slice(0, 6).map((m) => ({
          id: m.id,
          title: m.title,
          timeLabel: m.timeLabel,
          meta: m.meta,
          attendeeNames: m.faces
            ?.map((f) => f.name)
            .filter((name): name is string => Boolean(name)),
          attendeeAvatars: m.faces?.map((f) =>
            typeof f.avatar === "string" ? f.avatar : undefined
          ),
        })),
        emptyText: messages.home_widget_no_meetings(),
      },
    };
  }
  if (widget.builtin === "collabs") {
    return {
      id: widget.id,
      kind: "collabs",
      title: messages.home_daily_collabs(),
      size: widget.size,
      spaceName,
      theme: space?.theme,
      collabs: {
        items: model.collaborations.slice(0, 6).map((c) => ({
          id: c.id,
          title: c.title,
          meta: c.meta,
          status: c.status,
          names: c.faces
            .map((f) => f.name)
            .filter((name): name is string => Boolean(name)),
        })),
        emptyText: messages.home_widget_no_collabs(),
      },
    };
  }
  return undefined;
}

/** Pure static read-only Home widget face shared by chat widget reply thumbnails.
 *  Reuses the exact real Home primitives (`DynamicUiWidget`, `LoopFace`, `NextMeetingFace`,
 *  `MeetingDayFace`, `Glance`, `HomeDailyCollabRow`) with snapshot timestamp `nowMs`, zero
 *  timers/spinners/interactive handlers, and 1:1 Home visibility for unpinned empty builtins. */
export function buildStaticHomeWidgetView({
  messages,
  model,
  nowMs,
  task,
  widget,
  workspaceId,
}: {
  messages: ReturnType<typeof useCommaMessages>;
  model: HomeDeskRemindersModel;
  nowMs: number;
  task?: TaskViewModel | undefined;
  widget: HomeWidgetRecord;
  workspaceId: string;
}): HomeWidgetView | undefined {
  const { ui } = widget;
  if (ui) {
    const title = widget.title ?? messages.home_widget_menu();
    const payload = ui.payload as { type?: unknown } | null | undefined;
    const isSurface = Boolean(
      payload && typeof payload === "object" && payload.type === "surface"
    );
    return {
      title,
      bare: isSurface ? widget.size : undefined,
      renderBody: (size) =>
        workspaceId ? (
          <DynamicUiWidget
            answers={widget.answers}
            content={ui.payload}
            groupId={ui.groupId}
            live={false}
            part={ui.part}
            size={size}
            stateId={widget.id}
            workspaceId={workspaceId}
          />
        ) : (
          <p className="comma-widget-text">{ui.part.summary}</p>
        ),
    };
  }
  if (widget.loopId !== undefined) {
    const loop =
      model.loops.find(({ task: item }) => item.conversationId === widget.loopId) ??
      (task && task.statusBucket === "loops"
        ? {
            id: `loop:${task.conversationId}`,
            kind: "workspace_task" as const,
            meta: task.loopStop?.text ?? task.loopStanding?.text,
            metaTitle: task.loopStop?.text ?? task.loopStanding?.text,
            sortAt: task.updatedAt,
            status: "loops" as const,
            task,
            title: task.title,
          }
        : undefined);
    if (!loop) return undefined;
    return {
      title: loop.title,
      icon: taskStatusIcon(loop.status, {
        loopStanding: loop.task.loopStanding,
        loopStop: loop.task.loopStop,
        spins: false,
      }),
      renderBody: () => <LoopFace loop={loop} nowMs={nowMs} staticPreview />,
      testId: "fp-daily-loop",
    };
  }
  switch (widget.builtin) {
    case "meetings": {
      const { meetings } = model;
      if (meetings.length === 0 && !widget.kept) return undefined;
      return {
        title: messages.home_daily_meetings(),
        icon: (
          <CalendarLogo
            app={
              meetings.find(({ occurrence }) => occurrence)?.occurrence
                ?.sourceToolkit ??
              model.connectedSources.find(isCalendarCapableSource)?.appId
            }
          />
        ),
        count: meetings.length,
        bare: meetings.length > 0 ? "small" : undefined,
        testId: "fp-daily-meetings",
        renderBody: (size) =>
          meetings.length === 0 ? (
            <p className="comma-widget-caption">{messages.home_widget_no_meetings()}</p>
          ) : size === "small" ? (
            <NextMeetingFace
              actions={{}}
              meetings={meetings}
              now={nowMs}
              staticPreview
            />
          ) : (
            <MeetingDayFace
              actions={{}}
              meetings={meetings}
              now={nowMs}
              staticPreview
            />
          ),
      };
    }
    case "collabs": {
      const collabs = model.collaborations;
      if (collabs.length === 0 && !widget.kept) return undefined;
      return {
        title: messages.home_daily_collabs(),
        icon: <PeopleGroupIcon />,
        count: collabs.length,
        testId: "fp-daily-collabs",
        renderBody: (size, rows) =>
          collabs.length === 0 ? (
            <p className="comma-widget-caption">{messages.home_widget_no_collabs()}</p>
          ) : size === "small" ? (
            <Glance caption={collabs[0]!.title} value={String(collabs.length)} />
          ) : (
            <ul className="comma-fp-daily-list">
              {collabs.slice(0, rows).map((collab) => (
                <HomeDailyCollabRow collab={collab} key={collab.id} staticPreview />
              ))}
            </ul>
          ),
      };
    }
    case undefined:
      return undefined;
  }
}

/** One reading, and a line on what it is. */
function Glance({ caption, value }: { caption: string; value: string }) {
  return (
    <div className="comma-widget-glance">
      <span className="comma-widget-value">{value}</span>
      <p className="comma-widget-caption">{caption}</p>
    </div>
  );
}

/** What a Loop found last, and when it looked. */
function LoopFace({
  loop,
  nowMs,
  staticPreview = false,
}: {
  loop: HomeDailyLoopReminder;
  nowMs?: number | undefined;
  staticPreview?: boolean | undefined;
}) {
  const messages = useCommaMessages();
  const locale = useCommaLocale();
  const { latestAgentText, loop: standing, loopStanding, loopStop } = loop.task;
  const running = !staticPreview && loop.task.activityStatus === "running" && !loopStop;
  const checked = standing?.lastWakeAt;
  return (
    <>
      <p className="comma-widget-text">
        {meetingExcerpt(
          latestAgentText?.trim() || loop.task.lastMessage?.content,
          locale
        ) || messages.home_widget_loop_waiting()}
      </p>
      <div
        className="comma-widget-foot"
        data-tone={loopStop?.failed ? "error" : undefined}
        title={loop.metaTitle}
      >
        {running ? <LoaderIcon className="comma-task-status-spin size-3" /> : null}
        <span>
          {loopStop
            ? loopStop.text
            : running
              ? messages.home_widget_loop_running()
              : checked !== undefined
                ? messages.home_widget_loop_checked({
                    time: formatRelativeTime(checked, locale, nowMs ?? uiClock.now()),
                  })
                : loopStanding?.text}
        </span>
      </div>
    </>
  );
}

function HomeDailyCollabRow({
  collab,
  onCloseCollaboration,
  onLeaveCollaboration,
  onOpenCollaboration,
  onOpenTask,
  staticPreview = false,
}: {
  collab: HomeDailyCollabReminder;
  onCloseCollaboration?: ((task: TaskViewModel) => void) | undefined;
  onLeaveCollaboration?: ((collaboration: Collaboration) => void) | undefined;
  onOpenCollaboration?: ((collaboration: Collaboration) => void) | undefined;
  onOpenTask?: ((task: TaskViewModel) => void) | undefined;
  staticPreview?: boolean | undefined;
}) {
  const messages = useCommaMessages();
  const [menuOpen, setMenuOpen] = useState(false);
  const [confirmingLeave, setConfirmingLeave] = useState(false);
  const [confirmingClose, setConfirmingClose] = useState(false);

  const memberCollab =
    collab.kind === "collaboration" && collab.collaboration?.status === "active"
      ? collab.collaboration
      : undefined;
  const canLeave = Boolean(memberCollab && onLeaveCollaboration);

  const hostedCollabTask =
    collab.kind === "hosted_task" &&
    collab.task &&
    (collab.status === "in_progress" || collab.status === "needs_review") &&
    typeof collab.task.archiveVersion === "number" &&
    collab.task.archiveVersion > 0 &&
    collab.task.runsOn?.kind !== "stillfail" &&
    !collab.task.host
      ? collab.task
      : undefined;
  const canClose = Boolean(hostedCollabTask && onCloseCollaboration);
  const hasRowActions = canLeave || canClose;

  const interactive =
    collab.kind === "hosted_task"
      ? Boolean(collab.task && onOpenTask)
      : Boolean(collab.collaboration && onOpenCollaboration);

  const handleOpen = () => {
    if (collab.kind === "hosted_task" && collab.task) {
      onOpenTask?.(collab.task);
    } else if (collab.kind === "collaboration" && collab.collaboration) {
      onOpenCollaboration?.(collab.collaboration);
    }
  };

  const button = (
    <button
      className={
        hasRowActions
          ? "comma-fp-daily-row comma-fp-daily-row--has-actions"
          : "comma-fp-daily-row"
      }
      data-status={collab.status}
      data-testid="fp-daily-collab-row"
      disabled={!interactive}
      onClick={handleOpen}
      onMouseDown={(event) => event.preventDefault()}
      type="button"
    >
      <span
        aria-hidden="true"
        className="comma-fp-daily-glyph"
        data-status={collab.status}
      >
        {collab.status === "invited" ? (
          <NoteTextIcon className="size-3.5" />
        ) : collab.status === "in_progress" ? (
          staticPreview ? (
            taskStatusIcon("in_progress", { spins: false })
          ) : (
            <LoaderIcon className="comma-task-status-spin size-3.5" />
          )
        ) : collab.status === "needs_review" ? (
          taskStatusIcon("needs_review", { spins: false })
        ) : (
          taskStatusIcon("in_progress", { spins: false })
        )}
      </span>
      <span className="comma-fp-daily-copy">
        <span className="comma-fp-daily-row-title">{collab.title}</span>
        {collab.faces.length > 0 || collab.meta ? (
          <span className="comma-fp-daily-collab-meta">
            {collab.faces.length > 0 ? (
              <span
                aria-hidden="true"
                className="comma-fp-daily-collab-avatars"
                data-testid="fp-daily-collab-avatars"
              >
                <AvatarStack
                  max={3}
                  people={collab.faces}
                  size="2xs"
                  surface="row"
                  total={collab.faceTotal}
                />
              </span>
            ) : null}
            {collab.meta ? (
              <span className="comma-fp-daily-row-meta">{collab.meta}</span>
            ) : null}
          </span>
        ) : null}
      </span>
    </button>
  );

  if (!hasRowActions) {
    return <li className="comma-fp-daily-item">{button}</li>;
  }

  return (
    <li className="comma-fp-daily-item">
      <div
        className="comma-fp-daily-row-shell"
        data-menu-open={menuOpen ? "true" : undefined}
        onContextMenu={(event) => {
          event.preventDefault();
          setMenuOpen(true);
        }}
      >
        {button}
        <div className="comma-fp-daily-row-actions">
          <MenuTrigger isOpen={menuOpen} onOpenChange={setMenuOpen}>
            <AriaButton
              aria-label={messages.inbox_item_actions()}
              className="comma-fp-daily-row-action-btn"
              data-testid="fp-daily-collab-actions"
              onClick={(event) => event.stopPropagation()}
              onPointerDown={(event) => event.stopPropagation()}
            >
              <MoreHorizontalIcon className="size-4" />
            </AriaButton>
            <MenuPopover placement="bottom end">
              <Menu
                aria-label={messages.inbox_item_actions()}
                className="min-w-44 bg-popup-secondary px-sm py-sm shadow-2xl"
                onAction={(key) => {
                  if (String(key) === "leave") {
                    setConfirmingLeave(true);
                  } else if (String(key) === "close") {
                    setConfirmingClose(true);
                  }
                }}
              >
                {canLeave ? (
                  <MenuItem
                    contentClassName="h-8"
                    gutter="none"
                    icon={<CircleMinusOutlineIcon />}
                    id="leave"
                    tone="destructive"
                  >
                    {messages.people_member_leave()}
                  </MenuItem>
                ) : null}
                {canClose ? (
                  <MenuItem
                    contentClassName="h-8"
                    gutter="none"
                    icon={<CircleXIcon />}
                    id="close"
                    tone="destructive"
                  >
                    {messages.people_collab_close()}
                  </MenuItem>
                ) : null}
              </Menu>
            </MenuPopover>
          </MenuTrigger>
        </div>
      </div>
      {confirmingLeave && memberCollab ? (
        <Dialog
          actions={[
            {
              hierarchy: "secondary-gray",
              label: messages.people_member_leave_stay(),
              onPress: () => setConfirmingLeave(false),
            },
            {
              hierarchy: "destructive",
              label: messages.people_member_leave_confirm(),
              onPress: () => {
                setConfirmingLeave(false);
                onLeaveCollaboration?.(memberCollab);
              },
            },
          ]}
          description={messages.people_member_leave_description()}
          isOpen
          onOpenChange={(open) => {
            if (!open) setConfirmingLeave(false);
          }}
          title={
            collab.title.trim()
              ? messages.people_member_leave_title_named({ title: collab.title.trim() })
              : messages.people_member_leave_title()
          }
        />
      ) : null}
      {confirmingClose && hostedCollabTask ? (
        <Dialog
          actions={[
            {
              hierarchy: "secondary-gray",
              label: messages.people_cancel(),
              onPress: () => setConfirmingClose(false),
            },
            {
              hierarchy: "destructive",
              label: messages.people_collab_close_confirm(),
              onPress: () => {
                setConfirmingClose(false);
                onCloseCollaboration?.(hostedCollabTask);
              },
            },
          ]}
          description={messages.people_collab_close_description()}
          isOpen
          onOpenChange={(open) => {
            if (!open) setConfirmingClose(false);
          }}
          title={messages.people_collab_close_title()}
        />
      ) : null}
    </li>
  );
}
