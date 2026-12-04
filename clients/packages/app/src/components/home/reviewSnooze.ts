import { uiClock } from "@comma/ui/clock";
import { useSyncExternalStore } from "react";

/**
 * Snoozed Routine and needs_review Task entries for Home's review queue and rails.
 *
 * Stored in localStorage per workspace so deferring an item on Home keeps it
 * out of the immediate queue until its chosen reminder time, without losing it.
 */
const SNOOZE_STORAGE_KEY = "comma.homeReviewSnoozed.v1";
const SNOOZE_CHANGED_EVENT = "comma:home-review-snooze-changed";

export type ReviewSnoozeKind = "routine" | "task";

export interface ReviewSnoozeEntry {
  key: string;
  kind: ReviewSnoozeKind;
  label: string;
  snoozedAt: number;
  title: string;
  until: number;
  workspaceId: string;
}

export interface ReviewSnoozePreset {
  id: "later_today" | "tomorrow" | "next_week";
  label: string;
  timeText: string;
  until: number;
}

type SnoozeMap = Record<string, ReviewSnoozeEntry>;

const EMPTY_LIST: readonly ReviewSnoozeEntry[] = [];

let rawCache: { entries: SnoozeMap; raw: string | null } | undefined;
const workspaceCache = new Map<
  string,
  { nowBucket: number; source: SnoozeMap; items: readonly ReviewSnoozeEntry[] }
>();

function readRaw(): string | null {
  try {
    return globalThis.localStorage?.getItem(SNOOZE_STORAGE_KEY) ?? null;
  } catch {
    return null;
  }
}

function readAllSnoozes(): SnoozeMap {
  const raw = readRaw();
  if (rawCache && rawCache.raw === raw) return rawCache.entries;
  let entries: SnoozeMap = {};
  if (raw) {
    try {
      const parsed: unknown = JSON.parse(raw);
      if (parsed && typeof parsed === "object" && !Array.isArray(parsed)) {
        const clean: SnoozeMap = {};
        for (const [k, v] of Object.entries(parsed as Record<string, unknown>)) {
          if (
            v &&
            typeof v === "object" &&
            typeof (v as ReviewSnoozeEntry).key === "string" &&
            typeof (v as ReviewSnoozeEntry).until === "number" &&
            typeof (v as ReviewSnoozeEntry).workspaceId === "string" &&
            ((v as ReviewSnoozeEntry).kind === "routine" ||
              (v as ReviewSnoozeEntry).kind === "task")
          ) {
            clean[k] = v as ReviewSnoozeEntry;
          }
        }
        entries = clean;
      }
    } catch {
      entries = {};
    }
  }
  rawCache = { entries, raw };
  return entries;
}

function writeAllSnoozes(next: SnoozeMap) {
  const raw = JSON.stringify(next);
  let persisted = false;
  try {
    const storage = globalThis.localStorage;
    if (storage) {
      storage.setItem(SNOOZE_STORAGE_KEY, raw);
      persisted = true;
    }
  } catch {
    // Blocked storage still keeps session state via cache.
  }
  rawCache = { entries: next, raw: persisted ? raw : readRaw() };
  workspaceCache.clear();
  globalThis.window?.dispatchEvent(new CustomEvent(SNOOZE_CHANGED_EVENT));
}

export function reviewSnoozeStorageKey(
  workspaceId: string,
  kind: ReviewSnoozeKind,
  itemKey: string
): string {
  return `${workspaceId}\0${kind}\0${itemKey}`;
}

export function snoozeReviewItem(
  entry: Omit<ReviewSnoozeEntry, "snoozedAt">
): ReviewSnoozeEntry {
  const now = uiClock.now();
  const full: ReviewSnoozeEntry = { ...entry, snoozedAt: now };
  const current = readAllSnoozes();
  const id = reviewSnoozeStorageKey(entry.workspaceId, entry.kind, entry.key);
  const next: SnoozeMap = {};
  for (const [k, v] of Object.entries(current)) {
    if (v.until > now) next[k] = v;
  }
  next[id] = full;
  writeAllSnoozes(next);
  return full;
}

export function unsnoozeReviewItem(
  workspaceId: string,
  kind: ReviewSnoozeKind,
  itemKey: string
): void {
  const current = readAllSnoozes();
  const id = reviewSnoozeStorageKey(workspaceId, kind, itemKey);
  if (!(id in current)) return;
  const next = { ...current };
  delete next[id];
  writeAllSnoozes(next);
}

export function clearSnoozedReviewItems(workspaceId?: string): void {
  if (!workspaceId) {
    writeAllSnoozes({});
    return;
  }
  const current = readAllSnoozes();
  const next: SnoozeMap = {};
  for (const [k, v] of Object.entries(current)) {
    if (v.workspaceId !== workspaceId) next[k] = v;
  }
  writeAllSnoozes(next);
}

export function readSnoozedReviewItems(
  workspaceId: string,
  now = uiClock.now()
): readonly ReviewSnoozeEntry[] {
  if (!workspaceId) return EMPTY_LIST;
  const all = readAllSnoozes();
  // Bucket by minute so repeated reads within the same render stay identity-stable.
  const nowBucket = Math.floor(now / 60_000);
  const cached = workspaceCache.get(workspaceId);
  if (cached && cached.source === all && cached.nowBucket === nowBucket) {
    return cached.items;
  }
  const active = Object.values(all)
    .filter((entry) => entry.workspaceId === workspaceId && entry.until > now)
    .toSorted((a, b) => a.until - b.until || b.snoozedAt - a.snoozedAt);
  const items = active.length > 0 ? active : EMPTY_LIST;
  workspaceCache.set(workspaceId, { items, nowBucket, source: all });
  return items;
}

function subscribeSnoozes(listener: () => void) {
  if (!globalThis.window) return () => undefined;
  const handleStorage = (event: StorageEvent) => {
    if (event.key === SNOOZE_STORAGE_KEY) listener();
  };
  window.addEventListener(SNOOZE_CHANGED_EVENT, listener);
  window.addEventListener("storage", handleStorage);
  return () => {
    window.removeEventListener(SNOOZE_CHANGED_EVENT, listener);
    window.removeEventListener("storage", handleStorage);
  };
}

export function useSnoozedReviewItems(
  workspaceId: string
): readonly ReviewSnoozeEntry[] {
  return useSyncExternalStore(
    subscribeSnoozes,
    () => readSnoozedReviewItems(workspaceId),
    () => EMPTY_LIST
  );
}

function formatPresetClock(
  date: Date,
  locale: string,
  includeWeekday: boolean
): string {
  const isZh = locale.toLowerCase().startsWith("zh");
  const hh = String(date.getHours()).padStart(2, "0");
  const mm = String(date.getMinutes()).padStart(2, "0");
  if (isZh) {
    if (includeWeekday) {
      const weekday = new Intl.DateTimeFormat(locale, { weekday: "short" }).format(
        date
      );
      return `${weekday} ${hh}:${mm}`;
    }
    return `${hh}:${mm}`;
  }
  const time = new Intl.DateTimeFormat(locale, {
    hour: "numeric",
    minute: "2-digit",
  }).format(date);
  if (includeWeekday) {
    const weekday = new Intl.DateTimeFormat(locale, { weekday: "short" }).format(date);
    return `${weekday}, ${time}`;
  }
  return time;
}

/** Deterministic snooze presets relative to `now` (always supplied via `uiClock.now()`). */
export function getSnoozePresets(
  now: number,
  locale: string,
  labels: {
    laterToday: string;
    nextWeek: string;
    tomorrow: string;
  }
): readonly ReviewSnoozePreset[] {
  const base = new Date(now);
  const laterToday = new Date(base);
  if (base.getHours() < 19) {
    laterToday.setHours(20, 0, 0, 0);
  } else {
    laterToday.setTime(now + 2 * 60 * 60_000);
    laterToday.setMinutes(0, 0, 0);
  }

  const tomorrow = new Date(base);
  tomorrow.setDate(tomorrow.getDate() + 1);
  tomorrow.setHours(9, 0, 0, 0);

  const nextWeek = new Date(base);
  const day = nextWeek.getDay();
  const daysUntilMonday = day === 0 ? 1 : 8 - day;
  nextWeek.setDate(nextWeek.getDate() + daysUntilMonday);
  nextWeek.setHours(9, 0, 0, 0);

  return [
    {
      id: "later_today",
      label: labels.laterToday,
      timeText: formatPresetClock(laterToday, locale, false),
      until: laterToday.getTime(),
    },
    {
      id: "tomorrow",
      label: labels.tomorrow,
      timeText: formatPresetClock(tomorrow, locale, false),
      until: tomorrow.getTime(),
    },
    {
      id: "next_week",
      label: labels.nextWeek,
      timeText: formatPresetClock(nextWeek, locale, true),
      until: nextWeek.getTime(),
    },
  ];
}
