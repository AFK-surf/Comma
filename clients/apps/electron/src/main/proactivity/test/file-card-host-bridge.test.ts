import { EventEmitter } from "node:events";
import { describe, expect, it, vi } from "vitest";

const { logInfo, mockSpawn } = vi.hoisted(() => ({
  logInfo: vi.fn(),
  mockSpawn: vi.fn(),
}));
vi.mock("electron-log/main", () => ({ default: { info: logInfo } }));
vi.mock("node:child_process", () => ({ spawn: mockSpawn }));

import {
  FileCardHostBridge,
  spawnFileCardHostProcess,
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

  it("serializes windowCorner show without anchorRect or targetWindowNumber", () => {
    const host = fakeHost();
    const bridge = new FileCardHostBridge({
      executablePath: "/x",
      spawnHost: host.spawn,
      onEvent: () => undefined,
    });
    const { anchorRect: _a, targetWindowNumber: _w, ...base } = card;
    bridge.show({ ...base, placement: "windowCorner" });
    host.say({ type: "ready" });
    expect(host.written).toEqual([
      { type: "show", ...base, placement: "windowCorner" },
    ]);
    const serialized = host.written[0] as Record<string, unknown>;
    expect("anchorRect" in serialized).toBe(false);
    expect("targetWindowNumber" in serialized).toBe(false);
  });
});

describe("FileCardHostBridge: lanes R and T's rows", () => {
  const rows = {
    items: [
      {
        id: "mail-1#2",
        mailKey: "mail-1",
        lane: "R" as const,
        title: "API fix PRD",
        subtitle: "acme/api#7",
        primaryActionLabel: "Preview",
        dismissLabel: "Dismiss",
        draftId: "draft-1",
        draftRev: 2,
        intentEpoch: "ie-1",
        sourceKind: "github" as const,
      },
    ],
    anchorRect: { x: 10, y: 20, width: 800, height: 600 },
    targetWindowNumber: 42,
    appearance: "system" as const,
  };

  it("keeps the latest rows apart from the card until the host is ready, then writes both", () => {
    const host = fakeHost();
    const bridge = new FileCardHostBridge({
      executablePath: "/x",
      spawnHost: host.spawn,
      onEvent: () => undefined,
    });
    bridge.show(card);
    bridge.showProposals({ ...rows, items: [] });
    bridge.showProposals(rows);
    expect(host.written).toEqual([]);
    host.say({ type: "ready" });
    expect(host.written).toEqual([
      { type: "show", ...card },
      { type: "showProposals", ...rows },
    ]);
    bridge.hideProposals({ immediate: true });
    expect(host.written.at(-1)).toEqual({ type: "hideProposals", immediate: true });
  });

  it("rows taken down before the host is ready are never written, and the card stays queued", () => {
    const host = fakeHost();
    const bridge = new FileCardHostBridge({
      executablePath: "/x",
      spawnHost: host.spawn,
      onEvent: () => undefined,
    });
    bridge.show(card);
    bridge.showProposals(rows);
    bridge.hideProposals();
    host.say({ type: "ready" });
    expect(host.written).toEqual([{ type: "show", ...card }]);
  });

  it("hands on the reader's action on a row, and drops one it does not know", () => {
    const host = fakeHost();
    const events: FileCardHostEvent[] = [];
    const bridge = new FileCardHostBridge({
      executablePath: "/x",
      spawnHost: host.spawn,
      onEvent: (event) => events.push(event),
    });
    bridge.showProposals(rows);
    host.say({ type: "ready" });
    host.say({
      type: "proposalAction",
      action: "preview",
      itemId: "mail-1#2",
      mailKey: "mail-1",
    });
    host.say({ type: "proposalAction", action: "burn", itemId: "mail-1#2" });
    host.say({
      type: "proposalAction",
      action: "undo_discard",
      draftId: "draft-1",
      draftRev: 2,
      rowGeneration: 4,
    });
    // The pointer holds a row: its time left once let go.
    host.say({
      type: "proposalsHeld",
      items: [{ itemId: "mail-1#2", mailKey: "mail-1", remainingMs: 21_000 }],
    });
    // Too many rows, or a negative time: not the host's to say.
    host.say({ type: "proposalsHeld", items: [] });
    host.say({ type: "proposalsHeld", items: [{ itemId: "x", remainingMs: -1 }] });
    // A row whose time ran out on the host, which took it down.
    host.say({
      type: "proposalClosed",
      itemId: "mail-1#2",
      mailKey: "mail-1",
      reason: "timeout",
    });
    expect(events).toEqual([
      {
        type: "proposalAction",
        action: "preview",
        itemId: "mail-1#2",
        mailKey: "mail-1",
      },
      {
        type: "proposalAction",
        action: "undo_discard",
        draftId: "draft-1",
        draftRev: 2,
        rowGeneration: 4,
      },
      {
        type: "proposalsHeld",
        items: [{ itemId: "mail-1#2", mailKey: "mail-1", remainingMs: 21_000 }],
      },
      {
        type: "proposalClosed",
        itemId: "mail-1#2",
        mailKey: "mail-1",
        reason: "timeout",
      },
    ]);
  });

  it("moves the rows with their window once the host is ready, never starting it for that", () => {
    const host = fakeHost();
    const bridge = new FileCardHostBridge({
      executablePath: "/x",
      spawnHost: host.spawn,
      onEvent: () => undefined,
    });
    const moved = { x: 40, y: 10, width: 800, height: 600 };
    bridge.repositionProposals(moved, 42);
    expect(host.spawned()).toBe(0);
    bridge.showProposals(rows);
    bridge.repositionProposals(moved, 42);
    host.say({ type: "ready" });
    bridge.repositionProposals(moved, 42);
    expect(host.written).toEqual([
      { type: "showProposals", ...rows },
      { type: "repositionProposals", anchorRect: moved, targetWindowNumber: 42 },
    ]);
  });

  it("drops a queued show with 0 bytes written when cold-start host becomes ready past deadlineMonoMs", () => {
    // Late case: show queued at 480 ms with deadline 500 ms, host ready at 630 ms -> 0 show writes, skipped t1_late.
    let mono = 480;
    const lateHost = fakeHost();
    const lateEvents: FileCardHostEvent[] = [];
    const lateBridge = new FileCardHostBridge({
      executablePath: "/x",
      spawnHost: lateHost.spawn,
      onEvent: (e) => lateEvents.push(e),
      nowMono: () => mono,
    });
    lateBridge.show(card, { deadlineMonoMs: 500 });
    mono = 630;
    lateHost.say({ type: "ready" });
    expect(lateHost.written).toEqual([]);
    expect(lateEvents).toEqual([
      { type: "skipped", cardId: card.cardId, reason: "t1_late" },
    ]);

    // On-time control: host ready at 490 ms -> 1 show written.
    mono = 480;
    const okHost = fakeHost();
    const okEvents: FileCardHostEvent[] = [];
    const okBridge = new FileCardHostBridge({
      executablePath: "/x",
      spawnHost: okHost.spawn,
      onEvent: (e) => okEvents.push(e),
      nowMono: () => mono,
    });
    okBridge.show(card, { deadlineMonoMs: 500 });
    mono = 490;
    okHost.say({ type: "ready" });
    expect(okHost.written).toEqual([{ type: "show", ...card }]);
    expect(okEvents).toEqual([]);
  });

  it("forwards only [windowCorner] zero-PII stderr diagnostics to electron-log", () => {
    logInfo.mockClear();
    const stdout = Object.assign(new EventEmitter(), { setEncoding: vi.fn() });
    const stderr = Object.assign(new EventEmitter(), { setEncoding: vi.fn() });
    const stdin = Object.assign(new EventEmitter(), { writable: true, write: vi.fn() });
    const child = Object.assign(new EventEmitter(), {
      stdout,
      stderr,
      stdin,
      kill: vi.fn(),
    });
    mockSpawn.mockReturnValueOnce(child);

    spawnFileCardHostProcess("/x/ProactiveFileCardHost");
    stderr.emit("data", "noise line\n[windowCorner] trigger=show ");
    stderr.emit(
      "data",
      "frontmost=com.apple.Safari pid=42 match=layer0 win=1200x800@80,82 card=976,98 screens=1\nother err\n"
    );
    expect(logInfo).toHaveBeenCalledTimes(1);
    expect(logInfo).toHaveBeenCalledWith(
      "[file-card-host]",
      "[windowCorner] trigger=show frontmost=com.apple.Safari pid=42 match=layer0 win=1200x800@80,82 card=976,98 screens=1"
    );
  });

  it("supports inline preview NDJSON outbound messages and validates new proposalAction actions", () => {
    const host = fakeHost();
    const events: FileCardHostEvent[] = [];
    const bridge = new FileCardHostBridge({
      executablePath: "/x",
      spawnHost: host.spawn,
      onEvent: (event) => events.push(event),
    });

    bridge.showProposals({ ...rows, locale: "zh", canPause: true });
    host.say({ type: "ready" });
    bridge.showProposalPreview({
      itemId: "mail-1#2",
      mailKey: "mail-1",
      draftId: "draft-1",
      title: "Draft PRD",
      streaming: true,
      verified: false,
      steerBusy: false,
    });
    bridge.updateProposalPreview({
      itemId: "mail-1#2",
      draftRev: 2,
      bodyMarkdown: "# Refined",
      streaming: false,
      verified: true,
      steerBusy: false,
      steerError: "",
    });
    bridge.proposalCopied("mail-1#2");
    bridge.collapseProposalPreview();

    expect(host.written).toEqual([
      { type: "showProposals", ...rows, locale: "zh", canPause: true },
      {
        type: "showProposalPreview",
        itemId: "mail-1#2",
        mailKey: "mail-1",
        draftId: "draft-1",
        title: "Draft PRD",
        streaming: true,
        verified: false,
        steerBusy: false,
      },
      {
        type: "updateProposalPreview",
        itemId: "mail-1#2",
        draftRev: 2,
        bodyMarkdown: "# Refined",
        streaming: false,
        verified: true,
        steerBusy: false,
        steerError: "",
      },
      { type: "proposalCopied", itemId: "mail-1#2" },
      { type: "collapseProposalPreview" },
    ]);

    // Valid new proposalAction variants
    host.say({ type: "proposalAction", action: "pop_out", itemId: "mail-1#2" });
    host.say({ type: "proposalAction", action: "copy_draft", itemId: "mail-1#2" });
    host.say({ type: "proposalAction", action: "insert_back", itemId: "mail-1#2" });
    host.say({ type: "proposalAction", action: "create_task", itemId: "mail-1#2" });
    host.say({ type: "proposalAction", action: "collapse", itemId: "mail-1#2" });
    host.say({
      type: "proposalAction",
      action: "pause_30m",
      itemId: "mail-1#2",
      mailKey: "mail-1",
    });
    host.say({
      type: "proposalAction",
      action: "mute_site",
      itemId: "mail-1#2",
      siteHost: "acme.feishu.cn",
    });
    host.say({
      type: "proposalAction",
      action: "steer",
      itemId: "mail-1#2",
      instruction: "Make it shorter",
    });

    // Invalid steer (missing instruction, >500 UTF-8 bytes, NUL byte) & invalid mute_site (missing siteHost)
    host.say({ type: "proposalAction", action: "steer", itemId: "mail-1#2" });
    host.say({
      type: "proposalAction",
      action: "steer",
      itemId: "mail-1#2",
      instruction: "中".repeat(167), // 501 UTF-8 bytes
    });
    host.say({
      type: "proposalAction",
      action: "steer",
      itemId: "mail-1#2",
      instruction: "bad\u0000text",
    });
    host.say({ type: "proposalAction", action: "mute_site", itemId: "mail-1#2" });

    expect(
      events.map((e) => (e.type === "proposalAction" ? e.action : e.type))
    ).toEqual([
      "pop_out",
      "copy_draft",
      "insert_back",
      "create_task",
      "collapse",
      "pause_30m",
      "mute_site",
      "steer",
    ]);
  });
});
