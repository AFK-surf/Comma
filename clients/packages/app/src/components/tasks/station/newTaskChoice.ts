/**
 * Remembers the place and model/runtime the user last picked in the New task
 * window on this device, per workspace.
 *
 * Bounds: keeps at most 32 workspaces and 32 per-machine run entries per
 * workspace, dropping the least recently used entries first.
 */

const NEW_TASK_CHOICE_STORAGE_KEY = "comma.newTaskChoice";
const MAX_WORKSPACES = 32;
const MAX_RUN_ENTRIES = 32;

export interface NewTaskChoice {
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
  return next;
}
