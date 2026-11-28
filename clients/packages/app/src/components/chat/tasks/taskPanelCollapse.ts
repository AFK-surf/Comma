/**
 * Whether the reader has collapsed the Task details overlay panel.
 *
 * Stored in localStorage like Home's rail folds: shared across this origin's
 * windows and per device, since keeping the details open beside the transcript
 * is a property of the screen in front of the reader. Safe to lose: the panel
 * merely opens again by default.
 */
const COLLAPSE_STORAGE_KEY = "comma.taskDetailsCollapsed";
const COLLAPSE_CHANGED_EVENT = "comma:task-details-collapse-changed";

let cache: { collapsed: boolean; raw: string | null } | undefined;

function readRaw(): string | null {
  try {
    return globalThis.localStorage?.getItem(COLLAPSE_STORAGE_KEY) ?? null;
  } catch {
    return null;
  }
}

export function readTaskPanelCollapsed(): boolean {
  const raw = readRaw();
  if (cache && cache.raw === raw) return cache.collapsed;
  const collapsed = raw === "1";
  cache = { collapsed, raw };
  return collapsed;
}

export function setTaskPanelCollapsed(collapsed: boolean) {
  const raw = collapsed ? "1" : null;
  let persisted = false;
  try {
    const storage = globalThis.localStorage;
    if (storage) {
      if (raw === null) storage.removeItem(COLLAPSE_STORAGE_KEY);
      else storage.setItem(COLLAPSE_STORAGE_KEY, raw);
      persisted = true;
    }
  } catch {
    // A blocked write still applies for this session via the cache.
  }
  cache = { collapsed, raw: persisted ? raw : readRaw() };
  globalThis.window?.dispatchEvent(new CustomEvent(COLLAPSE_CHANGED_EVENT));
}

export function toggleTaskPanelCollapsed() {
  setTaskPanelCollapsed(!readTaskPanelCollapsed());
}

export function subscribeTaskPanelCollapsed(listener: () => void) {
  if (!globalThis.window) {
    return () => undefined;
  }

  const handleStorage = (event: StorageEvent) => {
    if (event.key === null || event.key === COLLAPSE_STORAGE_KEY) listener();
  };
  window.addEventListener(COLLAPSE_CHANGED_EVENT, listener);
  window.addEventListener("storage", handleStorage);
  return () => {
    window.removeEventListener(COLLAPSE_CHANGED_EVENT, listener);
    window.removeEventListener("storage", handleStorage);
  };
}
