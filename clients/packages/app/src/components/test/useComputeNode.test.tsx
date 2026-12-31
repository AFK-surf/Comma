import { installNativeBridgeMock } from "@comma/test-utils/native-bridge";
import { act, renderHook } from "@comma/test-utils/render";
import { beforeEach, expect, it, vi } from "vitest";
import type { ComputeNodeState } from "@comma/native-bridge";

import { useComputeNode } from "../useComputeNode";

const mock = {
  listener: undefined as ((state: ComputeNodeState) => void) | undefined,
  configure: vi.fn(),
  refresh: vi.fn(),
  openLogs: vi.fn(),
  clearCache: vi.fn(),
  retry: vi.fn(),
  get: vi.fn(),
};

beforeEach(() => {
  mock.configure.mockReset();
  mock.refresh.mockReset();
  mock.openLogs.mockReset();
  mock.clearCache.mockReset();
  mock.retry.mockReset();
  mock.get.mockReset();
  const bridge = installNativeBridgeMock({
    platform: "electron",
    computeNode: {
      configure: mock.configure,
      refresh: mock.refresh,
      openLogs: mock.openLogs,
      clearCache: mock.clearCache,
      retry: mock.retry,
    },
  });
  bridge.computeNode.state.get = mock.get;
  bridge.computeNode.state.subscribe = (listener) => {
    mock.listener = listener;
    return () => {
      mock.listener = undefined;
    };
  };
});

const sandboxState = (overrides: Partial<ComputeNodeState> = {}): ComputeNodeState => ({
  status: "disabled",
  desiredEnabled: false,
  eligible: true,
  revision: 1,
  ...overrides,
});

it("loads initial state and ignores older revisions", async () => {
  mock.get.mockResolvedValueOnce(
    sandboxState({
      status: "ready",
      desiredEnabled: true,
      usedBytes: 1_400_000_000,
      revision: 5,
    })
  );
  const { result } = renderHook(() => useComputeNode());
  await act(async () => {});
  expect(result.current.available).toBe(true);
  expect(result.current.state?.status).toBe("ready");
  expect(result.current.state?.usedBytes).toBe(1_400_000_000);

  // Older revision is ignored
  act(() =>
    mock.listener?.(
      sandboxState({ status: "disabled", desiredEnabled: false, revision: 4 })
    )
  );
  expect(result.current.state?.status).toBe("ready");

  // Newer revision is applied
  act(() =>
    mock.listener?.(
      sandboxState({ status: "migrating", desiredEnabled: true, revision: 6 })
    )
  );
  expect(result.current.state?.status).toBe("migrating");
});

it("dispatches configure, clearCache, and retry through the native bridge", async () => {
  mock.get.mockResolvedValueOnce(sandboxState({ status: "disabled", revision: 1 }));
  mock.configure.mockResolvedValueOnce(
    sandboxState({
      status: "preparing",
      desiredEnabled: true,
      downloadPercent: 40,
      revision: 2,
    })
  );
  mock.clearCache.mockResolvedValueOnce(
    sandboxState({
      status: "ready",
      desiredEnabled: true,
      usedBytes: 0,
      revision: 3,
    })
  );
  mock.retry.mockResolvedValueOnce(
    sandboxState({
      status: "preparing",
      desiredEnabled: true,
      downloadPercent: 0,
      revision: 4,
    })
  );

  const { result } = renderHook(() => useComputeNode());
  await act(async () => {});

  await act(async () => {
    await result.current.configure({ desiredEnabled: true });
  });
  expect(mock.configure).toHaveBeenCalledWith({ desiredEnabled: true });
  expect(result.current.state?.status).toBe("preparing");
  expect(result.current.state?.downloadPercent).toBe(40);

  await act(async () => {
    await result.current.clearCache();
  });
  expect(mock.clearCache).toHaveBeenCalledTimes(1);
  expect(result.current.state?.usedBytes).toBe(0);

  await act(async () => {
    await result.current.retry();
  });
  expect(mock.retry).toHaveBeenCalledTimes(1);
  expect(result.current.state?.revision).toBe(4);
});

it("surfaces a localized error when a bridge action fails", async () => {
  mock.get.mockResolvedValueOnce(sandboxState({ status: "disabled", revision: 1 }));
  mock.configure.mockRejectedValueOnce(new Error("carrier failed"));
  const { result } = renderHook(() => useComputeNode());
  await act(async () => {});

  await act(async () => {
    await result.current.configure({ desiredEnabled: true });
  });
  expect(result.current.error).toBeTruthy();
  expect(result.current.error).not.toContain("carrier failed");
});

it("reports unavailable in the web runtime", async () => {
  installNativeBridgeMock({ platform: "web" });
  const { result } = renderHook(() => useComputeNode());
  await act(async () => {});
  expect(result.current.available).toBe(false);
  expect(result.current.loading).toBe(false);
});

it("opens local logs without changing the observed state", async () => {
  const ready = sandboxState({ status: "ready", carrierPid: 42, runningSandboxes: 2 });
  mock.get.mockResolvedValueOnce(ready);
  mock.openLogs.mockResolvedValueOnce(undefined);
  const { result } = renderHook(() => useComputeNode());
  await act(async () => {});
  await act(async () => {
    await result.current.openLogs();
  });
  expect(mock.openLogs).toHaveBeenCalledOnce();
  expect(result.current.state).toEqual(ready);
  expect(result.current.pending).toBe(false);
});
