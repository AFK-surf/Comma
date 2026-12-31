import type {
  Collaboration,
  TaskRequestContact,
  TaskRequestPerson,
  UpcomingMeetingItem,
  UpcomingMeetingPlatform,
} from "@comma/core/contract";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import type {
  RecommendationEnvelope,
  RecommendationSource,
} from "@comma/recommendation-contract";
import { uiClock } from "@comma/ui/clock";
import { Dialog } from "@comma/ui/components/dialog";
import {
  CalendarIcon,
  CircleCheckIcon,
  CircleMinusOutlineIcon,
  CircleXIcon,
  NoteTextIcon,
  LoaderIcon,
  MoreHorizontalIcon,
  PlusSmallIcon,
} from "@comma/ui/components/icons";
import { Menu, MenuItem, MenuPopover, MenuTrigger } from "@comma/ui/components/menu";
import {
  GithubProviderLogo,
  GoogleCalendarProviderLogo,
  LinearProviderLogo,
  normalizeProviderBrandName,
  SlackProviderLogo,
} from "@comma/ui/components/provider-brand-logos";
import { taskStatusIcon } from "@comma/ui/components/task-workspace";
import { memo, useCallback, useMemo, useState, type MouseEvent } from "react";
import { Button as AriaButton } from "react-aria-components";
import { LinkProviderIcon } from "../links/linkPreviewCards";
import { AvatarStack, type Face } from "../people/AvatarStack";
import { dedupeSourcesByApp } from "../recommendations/briefingShared";
import type { TaskViewModel } from "../tasks/useWorkspaceTasks";
import { HomeCalendarConnectMenu } from "./HomeCalendarConnectMenu";
import type { HomeReviewItem } from "./homeReviewModels";

const MEETINGS_LIMIT = 5;
const TODOS_LIMIT = 5;
const LOOPS_LIMIT = 5;
const COLLABS_LIMIT = 5;
const CONNECTED_LOGOS_LIMIT = 5;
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

export interface HomeDailyRemindersModel {
  collaborations: readonly HomeDailyCollabReminder[];
  connectedLogoSources: readonly RecommendationSource[];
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
export function buildHomeDailyReminders({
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
}): HomeDailyRemindersModel {
  const allSources = envelope?.settings.sources ?? [];
  const connectedSources = allSources.filter((source) => source.enabled);
  const connectedLogoSources = dedupeSourcesByApp(connectedSources);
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
      href,
      id: `meeting:upcoming:${meeting.occurrenceKey}`,
      meta: platformLabel ?? shortAppName(source.appName),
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
        task.latestAgentText?.trim() ||
        task.lastMessage?.content?.trim() ||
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
        : task.latestAgentText?.trim() ||
          task.lastMessage?.content?.trim() ||
          undefined;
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
    connectedLogoSources,
    connectedSources,
    hasCalendarSource,
    loops,
    meetings: boundedMeetings,
    todos,
  };
}

export interface HomeDailyRemindersProps {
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
}

export const HomeDailyReminders = memo(function HomeDailyReminders({
  calendarConnected = false,
  collaborations,
  currentUserId,
  discovering = false,
  envelope,
  items,
  onCloseCollaboration,
  onConnectApps,
  onFocusItem,
  onLeaveCollaboration,
  onLinkContextMenu,
  onOpenCollaboration,
  onOpenTask,
  onOpenUrl,
  people,
  tasks,
  upcomingMeetings,
  upcomingMeetingsError = false,
  upcomingMeetingsLoading = false,
  workspaceId,
}: HomeDailyRemindersProps) {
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
      buildHomeDailyReminders({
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

  const hasConnectedApps = model.connectedSources.length > 0;
  const hasAnyReminderContent =
    hasConnectedApps ||
    model.hasCalendarSource ||
    model.meetings.length > 0 ||
    model.todos.length > 0 ||
    model.loops.length > 0 ||
    model.collaborations.length > 0;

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

  const showMeetingsConnect =
    model.meetings.length === 0 && !model.hasCalendarSource && Boolean(onConnectApps);
  const showMeetingsGroup = model.meetings.length > 0 || showMeetingsConnect;
  const showTodosGroup = model.todos.length > 0;
  const showLoopsGroup = model.loops.length > 0;
  const showCollabsGroup = model.collaborations.length > 0;
  const hasVisibleGroup =
    showMeetingsGroup || showTodosGroup || showLoopsGroup || showCollabsGroup;
  const showAllClear =
    !hasVisibleGroup &&
    (!model.hasCalendarSource || (!upcomingMeetingsLoading && !upcomingMeetingsError));

  return (
    <section
      aria-label={messages.home_daily_title()}
      className="comma-fp-daily"
      data-testid="fp-daily-reminders"
    >
      <div className="comma-fp-daily-scroll" data-testid="fp-daily-scroll">
        {/* Today's Meetings (personal workspaces with meetings or calendar connect CTA) */}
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
                  const meetingHref = meeting.href;
                  const interactive = Boolean(
                    (meeting.reviewItemId && onFocusItem) || (meetingHref && onOpenUrl)
                  );
                  const handleSelect = () => {
                    if (meeting.reviewItemId && onFocusItem) {
                      onFocusItem(meeting.reviewItemId);
                    } else if (meetingHref && onOpenUrl) {
                      onOpenUrl(
                        meetingHref,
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
                        onContextMenu={
                          meetingHref && onLinkContextMenu
                            ? (event) =>
                                onLinkContextMenu(
                                  event,
                                  meetingHref,
                                  meeting.sourceId
                                    ? { sourceId: meeting.sourceId }
                                    : undefined
                                )
                            : undefined
                        }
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
                          <span className="comma-fp-daily-time">
                            {meeting.timeLabel}
                          </span>
                        ) : null}
                      </button>
                    </li>
                  );
                })}
              </ul>
            ) : onConnectApps && workspaceId ? (
              <HomeCalendarConnectMenu workspaceId={workspaceId} />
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
        {showTodosGroup ? (
          <div className="comma-fp-daily-group" data-testid="fp-daily-todos">
            <div className="comma-fp-daily-group-head">
              <span className="comma-fp-daily-group-label">
                {messages.home_daily_todos()}
              </span>
              <span className="comma-fp-daily-group-count">{model.todos.length}</span>
            </div>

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
          </div>
        ) : null}

        {/* Scheduled & Loop workspace Tasks (disjoint from one-shot in-progress and Decision Desk) */}
        {showLoopsGroup ? (
          <div className="comma-fp-daily-group" data-testid="fp-daily-loops">
            <div className="comma-fp-daily-group-head">
              <span className="comma-fp-daily-group-label">
                {messages.home_daily_loops()}
              </span>
              <span className="comma-fp-daily-group-count">{model.loops.length}</span>
            </div>

            <ul className="comma-fp-daily-list">
              {model.loops.map((loop) => {
                const interactive = Boolean(onOpenTask);
                return (
                  <li className="comma-fp-daily-item" key={loop.id}>
                    <button
                      className="comma-fp-daily-row"
                      data-status={loop.status}
                      data-testid="fp-daily-loop-row"
                      disabled={!interactive}
                      onClick={() => onOpenTask?.(loop.task)}
                      type="button"
                    >
                      <span
                        aria-hidden="true"
                        className="comma-fp-daily-glyph"
                        data-status={loop.status}
                      >
                        {taskStatusIcon(loop.status, {
                          loopStanding: loop.task.loopStanding,
                          loopStop: loop.task.loopStop,
                          spins: false,
                        })}
                      </span>
                      <span className="comma-fp-daily-copy">
                        <span className="comma-fp-daily-row-title">{loop.title}</span>
                        {loop.meta ? (
                          <span
                            className="comma-fp-daily-row-meta"
                            title={loop.metaTitle}
                          >
                            {loop.meta}
                          </span>
                        ) : null}
                      </span>
                    </button>
                  </li>
                );
              })}
            </ul>
          </div>
        ) : null}

        {/* People Collaborations (active hosted Tasks together + joined/invited collaborations) */}
        {showCollabsGroup ? (
          <div className="comma-fp-daily-group" data-testid="fp-daily-collabs">
            <div className="comma-fp-daily-group-head">
              <span className="comma-fp-daily-group-label">
                {messages.home_daily_collabs()}
              </span>
              <span className="comma-fp-daily-group-count">
                {model.collaborations.length}
              </span>
            </div>

            <ul className="comma-fp-daily-list">
              {model.collaborations.map((collab) => (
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
          </div>
        ) : null}

        {/* Single quiet all-clear state when every group is empty and settled */}
        {showAllClear ? (
          <div className="comma-fp-daily-all-clear" data-testid="fp-daily-all-clear">
            <span
              aria-hidden="true"
              className="comma-fp-daily-glyph comma-fp-daily-all-clear-glyph"
            >
              <CircleCheckIcon className="size-3.5" />
            </span>
            <span className="comma-fp-daily-all-clear-copy">
              <span className="comma-fp-daily-all-clear-title">
                {messages.home_daily_all_clear_title()}
              </span>
              <span className="comma-fp-daily-all-clear-body">
                {messages.home_daily_all_clear_body()}
              </span>
            </span>
          </div>
        ) : null}
      </div>

      {/* Connected third-party apps footer — entire row opens connected apps management */}
      {onConnectApps ? (
        <div className="comma-fp-daily-footer">
          <button
            className="comma-fp-daily-footer-action"
            data-testid="fp-daily-footer-action"
            onClick={onConnectApps}
            type="button"
          >
            {hasConnectedApps ? (
              <>
                <span aria-hidden="true" className="comma-fp-daily-footer-logos">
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
                </span>
                <span className="comma-fp-daily-footer-action-label">
                  {messages.home_daily_sources_manage()}
                </span>
              </>
            ) : (
              <span className="comma-fp-daily-footer-action-label">
                <PlusSmallIcon aria-hidden className="size-3.5" />
                <span>{messages.home_daily_sources_add()}</span>
              </span>
            )}
          </button>
        </div>
      ) : null}
    </section>
  );
});

function HomeDailyCollabRow({
  collab,
  onCloseCollaboration,
  onLeaveCollaboration,
  onOpenCollaboration,
  onOpenTask,
}: {
  collab: HomeDailyCollabReminder;
  onCloseCollaboration?: ((task: TaskViewModel) => void) | undefined;
  onLeaveCollaboration?: ((collaboration: Collaboration) => void) | undefined;
  onOpenCollaboration?: ((collaboration: Collaboration) => void) | undefined;
  onOpenTask?: ((task: TaskViewModel) => void) | undefined;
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
          <LoaderIcon className="comma-task-status-spin size-3.5" />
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
