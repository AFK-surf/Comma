import { describe, expect, it } from "vitest";

import {
  FileCardHostBridge,
  type FileCardHostEvent,
  type FileCardHostProcess,
} from "../file-card-host-bridge";

const ignoreLine = (_line: string) => undefined;
const ignore = () => undefined;

function fakeHost() {
  const written: unknown[] = [];
  let line: (line: string) => void = ignoreLine;
  let exit: () => void = ignore;
  let spawned = 0;
  const process: FileCardHostProcess = {
    write: (value) => written.push(JSON.parse(value)),
    onLine: (listener) => {
      line = listener;
    },
    onExit: (listener) => {
      exit = listener;
    },
    kill: () => undefined,
  };
  return {
    spawn: () => {
      spawned++;
      return process;
    },
    written,
    say: (message: unknown) => line(JSON.stringify(message)),
    exit: () => exit(),
    spawned: () => spawned,
  };
}

const card = {
  cardId: "c1",
  fileName: "a.pdf",
  fileExtension: "PDF",
  fileKind: "file" as const,
  filePath: "/Users/ada/Downloads/a.pdf",
  reason: "r",
  sourceLabel: "Downloads",
  ageLabel: "12s ago",
  thumbnailPngBase64: null,
  actionMode: "copy_or_drag" as const,
  primaryActionLabel: "Copy",
  anchorRect: { x: 1, y: 2, width: 3, height: 4 },
  targetWindowNumber: 42,
  appearance: "system" as const,
};

describe("FileCardHostBridge", () => {
  it("holds the card until the host is ready, then reports what the host says about it", () => {
    const host = fakeHost();
    const events: FileCardHostEvent[] = [];
    const bridge = new FileCardHostBridge({
      executablePath: "/x",
      spawnHost: host.spawn,
      onEvent: (event) => events.push(event),
    });
    bridge.show({ ...card, preview: true, filePath: "" });
    expect(host.written).toEqual([]);
    host.say({ type: "ready" });
    expect(host.written).toEqual([
      { type: "show", ...card, preview: true, filePath: "" },
    ]);
    host.say({ type: "shown", cardId: "c1" });
    host.say({ type: "action", cardId: "c1", action: "dismiss" });
    host.say({ type: "action", cardId: "c1", action: "launch_missiles" });
    host.say({ type: "closed", cardId: "c1", reason: "auto_hidden" });
    host.say({ type: "skipped", cardId: "c2", reason: "anchor_offscreen" });
    expect(events).toEqual([
      { type: "shown", cardId: "c1" },
      { type: "action", cardId: "c1", action: "dismiss" },
      { type: "closed", cardId: "c1", reason: "auto_hidden" },
      { type: "skipped", cardId: "c2", reason: "anchor_offscreen" },
    ]);
    bridge.hide("c1", { immediate: true });
    expect(host.written.at(-1)).toEqual({
      type: "hide",
      cardId: "c1",
      immediate: true,
    });
  });

  it("does not start a host only to hide, and says when a host exits", () => {
    const host = fakeHost();
    const events: FileCardHostEvent[] = [];
    const bridge = new FileCardHostBridge({
      executablePath: "/x",
      spawnHost: host.spawn,
      onEvent: (event) => events.push(event),
    });
    bridge.hide("c1");
    expect(host.spawned()).toBe(0);
    bridge.show(card);
    host.exit();
    expect(events).toEqual([{ type: "exited" }]);
    bridge.show(card);
    expect(host.spawned()).toBe(2);
  });
});
