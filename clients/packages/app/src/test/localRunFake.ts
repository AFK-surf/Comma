import type { ProactiveLocalRunState } from "@comma/native-bridge";
import { act } from "@comma/test-utils/render";
import { vi } from "vitest";
import type {
  LocalRunAnswer,
  LocalRunBridge,
  PickDirectoryAnswer,
} from "../components/proactivity/useLocalRun";

const goesThrough = (): Promise<LocalRunAnswer> => Promise.resolve({ ok: true });
const picksFolder = (): Promise<PickDirectoryAnswer> =>
  Promise.resolve({ ok: true, targetDir: "/Users/lin/code/picked" });

/**
 * This Mac in workspace ws_1 as one device, and as the device the connector reports next; Main
 * numbers each entry of a scope (`scopeEpoch`).
 */
export const scopeD1 = {
  workspaceId: "ws_1",
  deviceId: "dev_1",
  userId: "lin@example.com",
  scopeEpoch: 1,
  userDisplay: "Lin Chen",
  workspaceName: "Acme",
  deviceName: "Lin’s MacBook Pro",
};
export const scopeD2 = {
  ...scopeD1,
  deviceId: "dev_2",
  scopeEpoch: 2,
  deviceName: "Lin’s Mac mini",
};

export const allTools: NonNullable<ProactiveLocalRunState["preferences"]> = [
  {
    runtime: "claude",
    enabled: true,
    available: true,
    accountSource: "local_cli",
    updatedAtMs: 0,
  },
  {
    runtime: "codex",
    enabled: true,
    available: true,
    accountSource: "local_cli",
    updatedAtMs: 0,
  },
  { runtime: "cursor", enabled: false, available: false, updatedAtMs: 0 },
  {
    runtime: "dsh",
    enabled: true,
    available: true,
    accountSource: "workspace",
    updatedAtMs: 0,
  },
  {
    runtime: "agy",
    enabled: true,
    available: true,
    accountSource: "local_cli",
    updatedAtMs: 0,
  },
];

export function ready(
  scope: typeof scopeD1,
  patch: Partial<ProactiveLocalRunState> = {}
): ProactiveLocalRunState {
  return {
    scope,
    status: "ready",
    preferences: allTools,
    choice: null,
    revision: 7,
    ...patch,
  };
}

/**
 * Main's local run snapshot and stateless commands as a window's bridge gives them, in memory:
 * the test publishes snapshots, and each command answers `{ ok: true }` unless it is held.
 */
export function fakeLocalRun(initial: ProactiveLocalRunState) {
  const listeners = new Set<(state: ProactiveLocalRunState) => void>();
  let current = initial;
  const bridge = {
    localRun: {
      subscribe: vi.fn((listener: (state: ProactiveLocalRunState) => void) => {
        listeners.add(listener);
        void Promise.resolve().then(() => {
          if (listeners.has(listener)) listener(current);
        });
        return () => {
          listeners.delete(listener);
        };
      }),
    },
    refreshLocalRun: vi.fn(goesThrough),
    setLocalCliPreference: vi.fn(goesThrough),
    pickTargetDirectory: vi.fn(picksFolder),
    saveLocalCliChoice: vi.fn(goesThrough),
    clearLocalCliChoice: vi.fn(goesThrough),
    runOnThisMac: vi.fn(goesThrough),
  } satisfies LocalRunBridge;
  return {
    bridge,
    publish: (next: ProactiveLocalRunState) =>
      act(() => {
        current = next;
        for (const listener of listeners) listener(next);
      }),
    hold<T = LocalRunAnswer>(command: {
      mockImplementationOnce(work: () => Promise<T>): unknown;
    }) {
      let release!: (answer: T) => void;
      command.mockImplementationOnce(
        () => new Promise<T>((resolve) => (release = resolve))
      );
      return (answer: T) =>
        act(async () => {
          release(answer);
        });
    },
  };
}
