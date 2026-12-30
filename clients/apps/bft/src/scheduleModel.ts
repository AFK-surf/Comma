import {
  scheduleKindValues,
  type BftAgentScheduleForm,
  type BftOrgSchedules,
  type BftSwarmSchedule,
} from "./api";
import { messages } from "./messages";

/**
 * The Scheduled view's filters over the loaded schedules. `all` keeps every
 * value of a filter; `query` matches visible text case-insensitively.
 */
export type ScheduleFilters = {
  kind: string;
  source: string;
  creator: string;
  status: string;
  query?: string;
};

export const allSchedules = "all";

export const noScheduleFilters: ScheduleFilters = {
  kind: allSchedules,
  source: allSchedules,
  creator: allSchedules,
  status: allSchedules,
  query: "",
};

/** The key the creator filter uses: a person by email, else by name, else their kind. */
export function creatorKey(schedule: BftSwarmSchedule) {
  const creator = schedule.creator;
  if (!creator) return "none";
  return creator.email ?? creator.name ?? `unnamed:${creator.kind}`;
}

/** A person as the dashboard shows people: name and email, or whichever is known. */
export function personLabel(
  creator: NonNullable<BftSwarmSchedule["creator"]>,
  unnamed: string
) {
  if (creator.name && creator.email) return `${creator.name} (${creator.email})`;
  return creator.name ?? creator.email ?? unnamed;
}

/** Short display name of a creator for compact table columns (email in tooltip/detail). */
export function creatorShortName(
  creator: NonNullable<BftSwarmSchedule["creator"]>,
  unnamed: string
) {
  return creator.name ?? creator.email ?? unnamed;
}

/** `paused` covers a schedule paused with its archived agent or stopped Loop. */
const statusOf = (schedule: BftSwarmSchedule) =>
  schedule.status === "active" ? "active" : "paused";

export type ScheduleGroupId = "recurring" | "once" | "stopped" | "private";

/**
 * The rows in the groups the table shows them under, in this order: the
 * running or not yet started ones that repeat (every day, every week, on
 * events, ...), the running ones
 * that run once (a reminder in two hours), the paused or stopped ones, then
 * other people's private reminders (whose state the viewer does not read).
 * Each group keeps the rows' order; an empty group is left out.
 */
export function groupSchedules<T extends BftSwarmSchedule>(
  rows: readonly T[]
): { id: ScheduleGroupId; rows: T[] }[] {
  const groups: Record<ScheduleGroupId, T[]> = {
    recurring: [],
    once: [],
    stopped: [],
    private: [],
  };
  for (const row of rows) {
    const id = row.private
      ? "private"
      : row.status !== "active" && row.status !== "pending"
        ? "stopped"
        : row.once
          ? "once"
          : "recurring";
    groups[id].push(row);
  }
  return (["recurring", "once", "stopped", "private"] as const)
    .map((id) => ({ id, rows: groups[id] }))
    .filter((group) => group.rows.length > 0);
}

/** Whether a non-private row has a failure or possible duplicate worth reviewing. */
export function needsAttention(schedule: BftSwarmSchedule): boolean {
  if (schedule.private) return false;
  return (
    schedule.status === "failed" ||
    schedule.last_outcome === "failed" ||
    schedule.duplicate === true
  );
}

/** Whether any filter or search text is active. */
export function hasActiveScheduleFilters(
  filters: ScheduleFilters,
  swarm = allSchedules
): boolean {
  return (
    swarm !== allSchedules ||
    filters.kind !== allSchedules ||
    filters.source !== allSchedules ||
    filters.creator !== allSchedules ||
    filters.status !== allSchedules ||
    Boolean(filters.query?.trim())
  );
}

function matchesQuery(
  schedule: BftSwarmSchedule & { swarm_name?: string | null },
  needle: string
): boolean {
  if (!needle) return true;
  // Private rows only expose target, swarm and creator name; never inspect hidden fields.
  const fields: (string | null | undefined)[] = schedule.private
    ? [
        schedule.agent_name,
        schedule.task_title,
        schedule.swarm_name,
        schedule.creator?.name,
      ]
    : [
        schedule.prompt,
        schedule.task_title,
        schedule.agent_name,
        schedule.swarm_name,
        schedule.recurrence,
        schedule.creator?.name,
        schedule.creator?.email,
        schedule.deliver_to?.name,
        schedule.created_in?.name,
      ];
  return fields.some((value) => value?.toLowerCase().includes(needle));
}

export function filterSchedules<
  T extends BftSwarmSchedule & { swarm_name?: string | null },
>(schedules: T[], filters: ScheduleFilters) {
  const needle = filters.query?.trim().toLowerCase() ?? "";
  // A private row comes without its source and status: only "all" keeps it
  // under those filters.
  return schedules.filter((schedule) => {
    if (filters.kind !== allSchedules && schedule.kind !== filters.kind) return false;
    if (
      filters.source !== allSchedules &&
      (schedule.private || schedule.source !== filters.source)
    )
      return false;
    if (filters.creator !== allSchedules && creatorKey(schedule) !== filters.creator)
      return false;
    if (filters.status === "attention") {
      if (!needsAttention(schedule)) return false;
    } else if (
      filters.status !== allSchedules &&
      (schedule.private || statusOf(schedule) !== filters.status)
    ) {
      return false;
    }
    return matchesQuery(schedule, needle);
  });
}

export type ScheduleSummary = {
  total: number;
  active: number;
  paused: number;
  attention: number;
  failed: number;
  duplicate: number;
  loops: number;
  privateCount: number;
  nextRunAt: string | null;
};

/** At-a-glance counts over the loaded rows; private rows never leak status counts. */
export function summarizeSchedules(rows: readonly BftSwarmSchedule[]): ScheduleSummary {
  let active = 0;
  let paused = 0;
  let attention = 0;
  let failed = 0;
  let duplicate = 0;
  let loops = 0;
  let privateCount = 0;
  let nextRunAt: string | null = null;

  for (const row of rows) {
    if (row.private) {
      privateCount += 1;
      continue;
    }
    if (row.type === "loop") loops += 1;
    if (row.status === "active") {
      active += 1;
      if (row.next_run_at && (!nextRunAt || row.next_run_at < nextRunAt)) {
        nextRunAt = row.next_run_at;
      }
    } else {
      paused += 1;
    }
    const isFailed = row.status === "failed" || row.last_outcome === "failed";
    if (isFailed) failed += 1;
    if (row.duplicate) duplicate += 1;
    if (isFailed || row.duplicate) attention += 1;
  }

  return {
    total: rows.length,
    active,
    paused,
    attention,
    failed,
    duplicate,
    loops,
    privateCount,
    nextRunAt,
  };
}

/** Each creator once, in the order they first appear, with how they read. */
export function scheduleCreators(
  schedules: BftSwarmSchedule[],
  unnamed: (kind: "chat" | "comma") => string
) {
  const creators = new Map<string, string>();
  for (const schedule of schedules) {
    const creator = schedule.creator;
    if (creator && !creators.has(creatorKey(schedule)))
      creators.set(creatorKey(schedule), personLabel(creator, unnamed(creator.kind)));
  }
  return [...creators].map(([id, label]) => ({ id, label }));
}

export const scheduleKinds = scheduleKindValues;

// Chat apps the shared provider names leave out.
const providerNames: Record<string, string> = {
  wechat: "WeChat",
  comma: "Comma",
};

/** A chat as people read it: its app, and private chat or group when known. */
export function chatPlaceLabel(place: BftSwarmSchedule["created_in"]): string | null {
  if (!place) return null;
  const t = messages.swarmTasks;
  const app =
    messages.project.providers[place.provider] ??
    providerNames[place.provider] ??
    place.provider;
  if (place.name) {
    return place.private === true
      ? t.privateChatWith(app, place.name)
      : t.namedChat(app, place.name);
  }
  if (place.private === true) return t.privateChat(app);
  if (place.private === false) return t.groupChat(app);
  return app;
}

/**
 * Where an agent schedule posts as the agent stated it ("not recorded"
 * when it did not say, never a guess), and where it was asked for. `null` for
 * a Task schedule or a Loop.
 */
export function schedulePlaces(schedule: BftSwarmSchedule): string | null {
  if (schedule.target !== "agent") return null;
  const t = messages.swarmTasks;
  const createdIn = chatPlaceLabel(schedule.created_in);
  // Where it posts first: a long name cuts what comes after it.
  return [
    t.postsTo(chatPlaceLabel(schedule.deliver_to) ?? t.notRecorded),
    createdIn ? t.createdIn(createdIn) : null,
  ]
    .filter(Boolean)
    .join(" · ");
}

/** Orders as the server does: next to run first, then none, private rows last. */
function runOrder(
  row: BftSwarmSchedule & { project?: string }
): [number, string, string, string, string] {
  const project = row.project ?? "";
  const type = row.type ?? "schedule";
  if (row.private) return [2, "", project, type, row.id];
  return row.next_run_at
    ? [0, row.next_run_at, project, type, row.id]
    : [1, "", project, type, row.id];
}

function dedupeSwarms<T extends { id: string }>(items: readonly T[]): T[] {
  const seen = new Set<string>();
  const out: T[] = [];
  for (const item of items) {
    if (!seen.has(item.id)) {
      seen.add(item.id);
      out.push(item);
    }
  }
  return out;
}

/**
 * The organization Schedules page after more pages: rows of every page in
 * one order (deduplicated by swarm, type and id); a Swarm a page read again
 * replaces its "more" with that page's; the next Swarms from the last
 * Swarms page read.
 */
export function mergeOrgPages(pages: readonly BftOrgSchedules[]): BftOrgSchedules {
  const [first, ...later] = pages;
  if (!first) throw new Error("mergeOrgPages needs a page");
  const more = new Map(first.more.map((swarm) => [swarm.id, swarm]));
  let next = first.next_swarm_cursor;
  const byKey = new Map(
    first.schedules.map((row) => [`${row.project}:${row.type}:${row.id}`, row])
  );
  let unavailable = [...first.unavailable];
  let loopsUnavailable = [...first.loops_unavailable];
  let swarms = [...first.swarms];
  const missingByKey = new Map(
    first.missing_presets.map((preset) => [`${preset.project}:${preset.key}`, preset])
  );

  for (const page of later) {
    const coveredProjects = new Set(page.swarms.map((swarm) => swarm.id));
    if (page.page_of) coveredProjects.add(page.page_of);
    for (const [key, preset] of missingByKey) {
      if (coveredProjects.has(preset.project)) missingByKey.delete(key);
    }
    for (const swarm of page.swarms) more.delete(swarm.id);
    for (const swarm of page.more) more.set(swarm.id, swarm);
    for (const row of page.schedules) {
      byKey.set(`${row.project}:${row.type}:${row.id}`, row);
    }
    for (const preset of page.missing_presets) {
      missingByKey.set(`${preset.project}:${preset.key}`, preset);
    }
    unavailable = dedupeSwarms([...unavailable, ...page.unavailable]);
    loopsUnavailable = dedupeSwarms([...loopsUnavailable, ...page.loops_unavailable]);
    swarms = dedupeSwarms([...swarms, ...page.swarms]);
    // A Swarm's own page leaves the Swarms cursor where it was.
    if (page.page_of === null) next = page.next_swarm_cursor;
  }

  const schedules = [...byKey.values()].toSorted((a, b) => {
    const [ra, ta, pa, tya, ida] = runOrder(a);
    const [rb, tb, pb, tyb, idb] = runOrder(b);
    return (
      ra - rb ||
      ta.localeCompare(tb) ||
      pa.localeCompare(pb) ||
      tya.localeCompare(tyb) ||
      ida.localeCompare(idb)
    );
  });

  return {
    ...first,
    schedules,
    missing_presets: [...missingByKey.values()],
    swarms,
    unavailable,
    loops_unavailable: loopsUnavailable,
    more: [...more.values()],
    next_swarm_cursor: next,
  };
}

/**
 * When an agent schedule runs, as an admin picks it: once at a local date
 * and time, every day / weekday / one day of the week at a time, every
 * interval, or a cron typed by hand. Every choice but the interval is in
 * `timezone`.
 */
export const timePresets = [
  "once",
  "daily",
  "weekdays",
  "weekly",
  "interval",
  "cron",
] as const;
export type TimePreset = (typeof timePresets)[number];

export type TimeChoice = {
  preset: TimePreset;
  /** `YYYY-MM-DDTHH:MM` for a datetime input. */
  date_time: string;
  /** `HH:MM`. */
  time: string;
  /** 0 is Sunday. */
  weekday: string;
  interval_value: string;
  interval_unit: BftAgentScheduleForm["interval_unit"];
  cron: string;
  timezone: string;
};

const twoDigits = (value: string) => value.padStart(2, "0");

/** The choice a saved form reads as: a cron of a known shape becomes its preset. */
export function choiceFromForm(form: BftAgentScheduleForm): TimeChoice {
  const base: TimeChoice = {
    preset: "daily",
    date_time: "",
    time: "09:00",
    weekday: "1",
    interval_value: form.interval_value,
    interval_unit: form.interval_unit,
    cron: form.cron,
    timezone: form.timezone || "UTC",
  };
  if (form.mode === "once")
    return { ...base, preset: "once", date_time: form.run_at.replace(" ", "T") };
  if (form.mode === "interval") return { ...base, preset: "interval" };
  const match = /^(\d{1,2}) (\d{1,2}) \* \* (\*|1-5|[0-6])$/.exec(form.cron.trim());
  if (!match) return { ...base, preset: form.cron.trim() ? "cron" : "daily" };
  const time = `${twoDigits(match[2] ?? "9")}:${twoDigits(match[1] ?? "0")}`;
  const day = match[3] ?? "*";
  if (day === "*") return { ...base, preset: "daily", time };
  if (day === "1-5") return { ...base, preset: "weekdays", time };
  return { ...base, preset: "weekly", time, weekday: day };
}

/** Whether `time` is a wall time `HH:MM` (00:00 to 23:59). */
export function validTime(time: string) {
  const match = /^(\d{1,2}):(\d{2})$/.exec(time.trim());
  return Boolean(match) && Number(match?.[1]) < 24 && Number(match?.[2]) < 60;
}

/**
 * The form the server takes for a choice. A time that is not `HH:MM` gives
 * an empty cron, which the server refuses, never a silent midnight.
 */
export function formFromChoice(choice: TimeChoice): BftAgentScheduleForm {
  const base = {
    run_at: "",
    interval_value: choice.interval_value,
    interval_unit: choice.interval_unit,
    cron: "",
    timezone: choice.timezone,
  };
  const [hour = "", minute = ""] = choice.time.trim().split(":");
  const at = validTime(choice.time) ? `${Number(minute)} ${Number(hour)} * *` : null;
  switch (choice.preset) {
    case "once":
      return { ...base, mode: "once", run_at: choice.date_time.replace("T", " ") };
    case "interval":
      return { ...base, mode: "interval" };
    case "daily":
      return { ...base, mode: "cron", cron: at ? `${at} *` : "" };
    case "weekdays":
      return { ...base, mode: "cron", cron: at ? `${at} 1-5` : "" };
    case "weekly":
      return { ...base, mode: "cron", cron: at ? `${at} ${choice.weekday}` : "" };
    default:
      return { ...base, mode: "cron", cron: choice.cron };
  }
}

const intervalUnitMinutes: Record<BftAgentScheduleForm["interval_unit"], number> = {
  minutes: 1,
  hours: 60,
  days: 1440,
};

/** What is missing or out of bounds in a choice before it can be saved, or `null`. */
export function choiceProblem(
  choice: TimeChoice,
  options?: { isLoop?: boolean }
): "time" | "date_time" | "interval" | null {
  if (
    ["daily", "weekdays", "weekly"].includes(choice.preset) &&
    !validTime(choice.time)
  )
    return "time";
  if (
    choice.preset === "once" &&
    !/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}$/.test(choice.date_time)
  )
    return "date_time";
  if (choice.preset === "interval") {
    if (!/^[1-9]\d*$/.test(choice.interval_value)) return "interval";
    if (options?.isLoop) {
      const minutes =
        Number(choice.interval_value) * intervalUnitMinutes[choice.interval_unit];
      if (minutes < 5 || minutes > 1440) return "interval";
    }
  }
  return null;
}

const commonTimeZones = [
  "Asia/Shanghai",
  "Asia/Hong_Kong",
  "Asia/Taipei",
  "Asia/Singapore",
  "Asia/Tokyo",
  "Asia/Seoul",
  "Asia/Kolkata",
  "Asia/Dubai",
  "Europe/London",
  "Europe/Paris",
  "Europe/Berlin",
  "America/New_York",
  "America/Chicago",
  "America/Denver",
  "America/Los_Angeles",
  "Australia/Sydney",
  "UTC",
];

/** Time zones to pick from: the viewer's and the current one first, then the common ones. */
export function timeZoneChoices(current: string, viewer?: string) {
  return [
    ...new Set([current, viewer, ...commonTimeZones].filter(Boolean)),
  ] as string[];
}
