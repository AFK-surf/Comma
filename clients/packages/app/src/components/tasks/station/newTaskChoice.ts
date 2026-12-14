import { useCallback, useSyncExternalStore } from "react";

/**
 * Remembers the place and model/runtime the user last picked in the New task
 * window on this device, per workspace, and what `/new-task` makes when its
 * choices are remembered (Settings › General › /new-task): the kind, and the
 * recipient of a request or the person of a Task together.
 *
 * Bounds: keeps at most 32 workspaces and 32 per-machine run entries per
 * workspace, dropping the least recently used entries first. Each change is
 * told to this tab's subscribers at once and to other tabs by `storage`.
 */

const NEW_TASK_CHOICE_STORAGE_KEY = "comma.newTaskChoice";
const MAX_WORKSPACES = 32;
const MAX_RUN_ENTRIES = 32;
// Who is told of a change in this tab (`subscribeNewTaskChoice`).
const listeners = new Set<() => void>();

/** What a `/new-task` card makes. */
export type SlashTaskKind = "task" | "request" | "together";

export interface NewTaskChoice {
  slashKind?: SlashTaskKind;
  slashTargetGrantId?: string;
  slashPersonId?: string;
  machine?: string;
  cloudModel?: string;
  cloudEffort?: string;
  sandboxRun?: string;
  sandboxEffort?: string;
  repo?: string;
  base?: string;
  stillfailRuns?: Record<string, string>;
  stationRuns?: Record<string, string>;
  stationEfforts?: Record<string, string>;
}

export interface NewTaskChoicePatch {
  slashKind?: SlashTaskKind | undefined;
  slashTargetGrantId?: string | undefined;
  slashPersonId?: string | undefined;
  machine?: string | undefined;
  cloudModel?: string | undefined;
  cloudEffort?: string | null | undefined;
  sandboxRun?: string | undefined;
  sandboxEffort?: string | null | undefined;
  repo?: string | undefined;
  base?: string | null | undefined;
  stillfailRuns?: Record<string, string> | undefined;
  stationRuns?: Record<string, string> | undefined;
  stationEfforts?: Record<string, string | null> | undefined;
}

function asNonEmptyString(value: unknown): string | undefined {
  return typeof value === "string" && value.length > 0 ? value : undefined;
}

function asSlashKind(value: unknown): SlashTaskKind | undefined {
  return value === "task" || value === "request" || value === "together"
    ? value
    : undefined;
}

function parseRunMap(raw: unknown): Record<string, string> | undefined {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return undefined;
  const entries = Object.entries(raw as Record<string, unknown>)
    .filter(([k, v]) => k.length > 0 && typeof v === "string" && v.length > 0)
    .slice(-MAX_RUN_ENTRIES) as [string, string][];
  return entries.length > 0 ? Object.fromEntries(entries) : undefined;
}

function parseChoice(raw: unknown): NewTaskChoice | undefined {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return undefined;
  const obj = raw as Record<string, unknown>;
  const slashKind = asSlashKind(obj.slashKind);
  const slashTargetGrantId = asNonEmptyString(obj.slashTargetGrantId);
  const slashPersonId = asNonEmptyString(obj.slashPersonId);
  const machine = asNonEmptyString(obj.machine);
  const cloudModel = asNonEmptyString(obj.cloudModel);
  const cloudEffort = asNonEmptyString(obj.cloudEffort);
  const sandboxRun = asNonEmptyString(obj.sandboxRun);
  const sandboxEffort = asNonEmptyString(obj.sandboxEffort);
  const repo = asNonEmptyString(obj.repo);
  const base = asNonEmptyString(obj.base);
  const stillfailRuns = parseRunMap(obj.stillfailRuns);
  const stationRuns = parseRunMap(obj.stationRuns);
  const stationEfforts = parseRunMap(obj.stationEfforts);
  if (
    !slashKind &&
    !slashTargetGrantId &&
    !slashPersonId &&
    !machine &&
    !cloudModel &&
    !cloudEffort &&
    !sandboxRun &&
    !sandboxEffort &&
    !repo &&
    !base &&
    !stillfailRuns &&
    !stationRuns &&
    !stationEfforts
  )
    return undefined;
  return {
    ...(slashKind ? { slashKind } : {}),
    ...(slashTargetGrantId ? { slashTargetGrantId } : {}),
    ...(slashPersonId ? { slashPersonId } : {}),
    ...(machine ? { machine } : {}),
    ...(cloudModel ? { cloudModel } : {}),
    ...(cloudEffort ? { cloudEffort } : {}),
    ...(sandboxRun ? { sandboxRun } : {}),
    ...(sandboxEffort ? { sandboxEffort } : {}),
    ...(repo ? { repo } : {}),
    ...(base ? { base } : {}),
    ...(stillfailRuns ? { stillfailRuns } : {}),
    ...(stationRuns ? { stationRuns } : {}),
    ...(stationEfforts ? { stationEfforts } : {}),
  };
}

function readAllChoices(): Record<string, NewTaskChoice> {
  try {
    const raw = globalThis.localStorage?.getItem(NEW_TASK_CHOICE_STORAGE_KEY);
    if (!raw) return {};
    const parsed: unknown = JSON.parse(raw);
    if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) return {};
    const out: Record<string, NewTaskChoice> = {};
    for (const [workspace, value] of Object.entries(
      parsed as Record<string, unknown>
    ).slice(-MAX_WORKSPACES)) {
      if (!workspace) continue;
      const choice = parseChoice(value);
      if (choice) out[workspace] = choice;
    }
    return out;
  } catch {
    return {};
  }
}

function mergeRunMap(
  current: Record<string, string> | undefined,
  patch: Record<string, string | null> | undefined
): Record<string, string> | undefined {
  if (!patch) return current;
  const merged = new Map<string, string>(Object.entries(current ?? {}));
  for (const [key, value] of Object.entries(patch)) {
    if (!key) continue;
    merged.delete(key);
    if (value) merged.set(key, value);
  }
  const entries = Array.from(merged.entries()).slice(-MAX_RUN_ENTRIES);
  return entries.length > 0 ? Object.fromEntries(entries) : undefined;
}

/** The New task selection last remembered for `workspace` on this device. */
export function readNewTaskChoice(workspace: string): NewTaskChoice | undefined {
  if (!workspace) return undefined;
  return readAllChoices()[workspace];
}

/** Updates and persists the remembered New task selection for `workspace`. */
export function updateNewTaskChoice(
  workspace: string,
  patch: NewTaskChoicePatch
): NewTaskChoice {
  const all = readAllChoices();
  const prev = all[workspace] ?? {};
  const slashKind = patch.slashKind ?? prev.slashKind;
  const slashTargetGrantId = patch.slashTargetGrantId ?? prev.slashTargetGrantId;
  const slashPersonId = patch.slashPersonId ?? prev.slashPersonId;
  const machine = patch.machine ?? prev.machine;
  const cloudModel = patch.cloudModel ?? prev.cloudModel;
  const cloudEffort =
    patch.cloudEffort === null ? undefined : (patch.cloudEffort ?? prev.cloudEffort);
  const sandboxRun = patch.sandboxRun ?? prev.sandboxRun;
  const sandboxEffort =
    patch.sandboxEffort === null
      ? undefined
      : (patch.sandboxEffort ?? prev.sandboxEffort);
  const repo = patch.repo ?? prev.repo;
  const base = patch.base === null ? undefined : (patch.base ?? prev.base);
  const stillfailRuns = mergeRunMap(prev.stillfailRuns, patch.stillfailRuns);
  const stationRuns = mergeRunMap(prev.stationRuns, patch.stationRuns);
  const stationEfforts = mergeRunMap(prev.stationEfforts, patch.stationEfforts);

  const next: NewTaskChoice = {
    ...(slashKind ? { slashKind } : {}),
    ...(slashTargetGrantId ? { slashTargetGrantId } : {}),
    ...(slashPersonId ? { slashPersonId } : {}),
    ...(machine ? { machine } : {}),
    ...(cloudModel ? { cloudModel } : {}),
    ...(cloudEffort ? { cloudEffort } : {}),
    ...(sandboxRun ? { sandboxRun } : {}),
    ...(sandboxEffort ? { sandboxEffort } : {}),
    ...(repo ? { repo } : {}),
    ...(base ? { base } : {}),
    ...(stillfailRuns ? { stillfailRuns } : {}),
    ...(stationRuns ? { stationRuns } : {}),
    ...(stationEfforts ? { stationEfforts } : {}),
  };

  delete all[workspace];
  all[workspace] = next;
  const bounded = Object.fromEntries(Object.entries(all).slice(-MAX_WORKSPACES));
  try {
    globalThis.localStorage?.setItem(
      NEW_TASK_CHOICE_STORAGE_KEY,
      JSON.stringify(bounded)
    );
  } catch {
    // Browser storage is best effort; the open dialog keeps its state.
  }
  for (const listener of listeners) listener();
  return next;
}

function onStorage(event: StorageEvent) {
  if (event.key !== null && event.key !== NEW_TASK_CHOICE_STORAGE_KEY) return;
  for (const listener of listeners) listener();
}

/**
 * Calls `listener` whenever a remembered New task selection changes: in this tab at once, in another by `storage`.
 * Returns the unsubscribe.
 */
export function subscribeNewTaskChoice(listener: () => void): () => void {
  if (listeners.size === 0) globalThis.addEventListener?.("storage", onStorage);
  listeners.add(listener);
  return () => {
    listeners.delete(listener);
    if (listeners.size === 0) globalThis.removeEventListener?.("storage", onStorage);
  };
}

// One parse per stored text, so a snapshot keeps its identity until the text changes.
let snapshot: { raw: string | null; all: Record<string, NewTaskChoice> } | undefined;

function readStoredText(): string | null {
  try {
    return globalThis.localStorage?.getItem(NEW_TASK_CHOICE_STORAGE_KEY) ?? null;
  } catch {
    return null;
  }
}

function snapshotChoices(): Record<string, NewTaskChoice> {
  const raw = readStoredText();
  if (!snapshot || snapshot.raw !== raw) snapshot = { raw, all: readAllChoices() };
  return snapshot.all;
}

/** The remembered New task selection for `workspace`, kept current as it changes here or in another tab. */
export function useNewTaskChoice(workspace: string): NewTaskChoice | undefined {
  const get = useCallback(
    () => (workspace ? snapshotChoices()[workspace] : undefined),
    [workspace]
  );
  return useSyncExternalStore(subscribeNewTaskChoice, get, get);
}
