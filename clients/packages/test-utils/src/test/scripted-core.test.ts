import { describe, expect, it } from "vitest";
import { createScriptedCore } from "../scripted-core";

const item = (id: string, title: string) => ({ id, title, status: "running" });

describe("a scripted core", () => {
  it("sends a change to one item of a keyed list as that item's change, as the core does", async () => {
    const core = createScriptedCore();
    const seen: { items: { id: string }[] }[] = [];
    const waiters: Array<{ count: number; resolve: () => void }> = [];
    const waitForSeenCount = (count: number) =>
      seen.length >= count
        ? Promise.resolve()
        : new Promise<void>((resolve) => {
            waiters.push({ count, resolve });
          });
    core.client.subscribe(
      { topic: "tasks", workspace: "" },
      (v) => {
        seen.push(v as never);
        for (let i = waiters.length - 1; i >= 0; i -= 1) {
          if (seen.length >= waiters[i]!.count) {
            waiters.splice(i, 1)[0]!.resolve();
          }
        }
      },
      () => undefined
    );
    const firstExpectedCount = seen.length + 1;
    core.emit("tasks", {
      items: [item("a", "A"), item("b", "B")],
      source: "live-sync",
    });
    await waitForSeenCount(firstExpectedCount);
    const secondExpectedCount = seen.length + 1;
    core.emit("tasks", {
      items: [item("a", "A2"), item("b", "B")],
      source: "live-sync",
    });
    await waitForSeenCount(secondExpectedCount);
    const [before, after] = seen.slice(-2);
    expect(after!.items[0]).toMatchObject({ title: "A2" });
    expect(after!.items[1]).toBe(before!.items[1]);
  });
});
