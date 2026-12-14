import { act, renderHook } from "@comma/test-utils/render";
import { afterEach, expect, it, vi } from "vitest";
import {
  readNewTaskChoice,
  subscribeNewTaskChoice,
  updateNewTaskChoice,
  useNewTaskChoice,
} from "../newTaskChoice";

afterEach(() => {
  localStorage.clear();
});

it("remembers what /new-task makes beside the place and model, and keeps the rest when one changes", () => {
  updateNewTaskChoice("w1", { machine: "st_mac", stationRuns: { st_mac: "work\t" } });
  updateNewTaskChoice("w1", { slashKind: "request", slashTargetGrantId: "trg_alex" });
  updateNewTaskChoice("w1", { slashPersonId: "u_alex" });

  expect(readNewTaskChoice("w1")).toEqual({
    slashKind: "request",
    slashTargetGrantId: "trg_alex",
    slashPersonId: "u_alex",
    machine: "st_mac",
    stationRuns: { st_mac: "work\t" },
  });
});

it("drops a stored kind it does not know", () => {
  localStorage.setItem(
    "comma.newTaskChoice",
    JSON.stringify({ w1: { slashKind: "meeting", machine: "salix" } })
  );

  expect(readNewTaskChoice("w1")).toEqual({ machine: "salix" });
});

it("tells subscribers of a change here and of one another tab stored", () => {
  const told = vi.fn();
  const stop = subscribeNewTaskChoice(told);

  updateNewTaskChoice("w1", { slashKind: "together" });
  expect(told).toHaveBeenCalledTimes(1);

  window.dispatchEvent(new StorageEvent("storage", { key: "comma.newTaskChoice" }));
  expect(told).toHaveBeenCalledTimes(2);
  window.dispatchEvent(new StorageEvent("storage", { key: "comma.client-settings" }));
  expect(told).toHaveBeenCalledTimes(2);

  stop();
  updateNewTaskChoice("w1", { slashKind: "task" });
  expect(told).toHaveBeenCalledTimes(2);
});

it("keeps a hook's choice current as the workspace's choice changes", () => {
  const { result } = renderHook(() => useNewTaskChoice("w1"));
  expect(result.current).toBeUndefined();

  act(() => {
    updateNewTaskChoice("w1", { slashKind: "request", slashTargetGrantId: "trg_alex" });
  });
  expect(result.current).toEqual({
    slashKind: "request",
    slashTargetGrantId: "trg_alex",
  });

  const before = result.current;
  act(() => {
    updateNewTaskChoice("w2", { machine: "salix" });
  });
  // Another workspace's change leaves this one's choice as it was.
  expect(result.current).toEqual(before);
});
