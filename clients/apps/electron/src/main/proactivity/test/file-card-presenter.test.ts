import { describe, expect, it } from "vitest";

import { ActiveProposalArbiter } from "../arbiter-and-governance";
import {
  FileCardHostBridge,
  type FileCardHostEvent,
  type FileCardHostProcess,
  type FileCardShowInput,
} from "../file-card-host-bridge";
import {
  FileCardPresenter,
  type FileCardHostLike,
  type FileCardSlotEvent,
} from "../file-card-presenter";
import { ProactivityService } from "../proactivity-service";
import { testClock } from "./fakes";

function sampleCard(cardId: string, fileName = "report.pdf"): FileCardShowInput {
  return {
    cardId,
    fileName,
    fileExtension: "PDF",
    fileKind: "file",
    filePath: `/tmp/${fileName}`,
    reason: "Delivered during call",
    sourceLabel: "Voice call",
    ageLabel: "now",
    thumbnailPngBase64: null,
    actionMode: "copy_or_drag",
    primaryActionLabel: "Copy",
    anchorRect: { x: 100, y: 100, width: 400, height: 300 },
    targetWindowNumber: 1,
    appearance: "system",
  };
}

function makeFakeHostFactory() {
  const ops: string[] = [];
  const emitters: ((event: FileCardHostEvent) => void)[] = [];
  const wireIds: string[] = [];
  let droppedOcr = 0;
  const createCardHost = (
    onEvent: (event: FileCardHostEvent) => void
  ): FileCardHostLike => {
    const gen = emitters.length + 1;
    emitters.push(onEvent);
    ops.push(`spawn#${gen}`);
    return {
      show: (card) => {
        wireIds.push(card.cardId);
        ops.push(`show#${gen}:${card.cardId}`);
      },
      reposition: (id) => ops.push(`reposition#${gen}:${id}`),
      updateMode: (id) => ops.push(`updateMode#${gen}:${id}`),
      hide: (id, opts) =>
        ops.push(`hide#${gen}:${id}:${opts?.immediate ? "imm" : "soft"}`),
      showProposals: () => ops.push(`showProposals#${gen}`),
      repositionProposals: () => ops.push(`repositionProposals#${gen}`),
      hideProposals: (opts) =>
        ops.push(`hideProposals#${gen}:${opts?.immediate ? "imm" : "soft"}`),
      ocrImage: (reqId) => ops.push(`ocr#${gen}:${reqId}`),
      dropPendingOcr: () => {
        droppedOcr++;
        ops.push(`dropPendingOcr#${gen}`);
      },
      quit: () => ops.push(`quit#${gen}`),
    };
  };
  return {
    ops,
    wireIds,
    droppedOcr: () => droppedOcr,
    createCardHost,
    emit: (genIndex: number, event: FileCardHostEvent) => emitters[genIndex]?.(event),
  };
}

function makeProactivityService(presenter: FileCardPresenter) {
  const clock = testClock();
  const service = new ProactivityService({
    clock,
    homeDirectory: "/Users/lin",
    fileCardPresenter: presenter,
    createSensor: () => ({
      start: async () => undefined,
      stop: async () => undefined,
      session: undefined,
    }),
    statProbe: async () => null,
    spotlight: async () => ({ paths: [], truncated: false }),
    thumbnail: async () => null,
    openAccessibilityPermission: async () => true,
    publish: () => undefined,
  });
  return { clock, service };
}

describe("FileCardPresenter", () => {
  it("preempts active proactivity card and proposals on explicit show without touching proactivity governance", () => {
    const fake = makeFakeHostFactory();
    const arbiter = new ActiveProposalArbiter();
    const presenter = new FileCardPresenter({
      createCardHost: fake.createCardHost,
      arbiter,
    });
    const proactiveEvents: FileCardSlotEvent[] = [];
    const explicitEvents: FileCardSlotEvent[] = [];

    expect(arbiter.requestFileCard()).toBe("show");
    expect(
      presenter.showProactive(sampleCard("pf-1"), undefined, (ev) =>
        proactiveEvents.push(ev)
      )
    ).toBe(true);
    presenter.showProposals({
      items: [],
      anchorRect: { x: 0, y: 0, width: 200, height: 100 },
      targetWindowNumber: 1,
      appearance: "system",
    });

    expect(
      presenter.showExplicit(sampleCard("exp-1"), (ev) => explicitEvents.push(ev))
    ).toBe(true);
    const wire1 = fake.wireIds.at(-1)!;
    expect(wire1).toBe("exp:1");
    expect(presenter.activeOwner).toBe("explicit");
    expect(presenter.activeCardId).toBe("exp-1");
    expect(fake.ops).toContain("hideProposals#1:imm");
    expect(proactiveEvents).toEqual([
      { type: "closed", cardId: "pf-1", reason: "explicit_surface" },
    ]);

    // Owner isolation: proactivity hide cannot touch explicit card.
    expect(presenter.hide("proactivity", "exp-1", { immediate: true })).toBe(false);
    expect(presenter.activeCardId).toBe("exp-1");

    // Host receipt with internal wireCardId maps back to caller's external cardId.
    fake.emit(0, { type: "shown", cardId: wire1 });
    expect(explicitEvents).toEqual([{ type: "shown", cardId: "exp-1" }]);
  });

  it("keeps explicit card alive when ProactivityService stops, drops pending OCR, and quits idle host once last explicit card closes", async () => {
    const fake = makeFakeHostFactory();
    const presenter = new FileCardPresenter({ createCardHost: fake.createCardHost });
    const { service } = makeProactivityService(presenter);

    await service.setFeatureEnabled(true);
    expect(presenter.ocrImage("ocr-1", "/tmp/shot.png")).toBe(true);
    expect(presenter.showExplicit(sampleCard("exp-call-1"))).toBe(true);
    const wire1 = fake.wireIds.at(-1)!;
    expect(presenter.hostRunning).toBe(true);

    await service.setFeatureEnabled(false);
    await service.close();
    expect(presenter.hostRunning).toBe(true);
    expect(presenter.activeOwner).toBe("explicit");
    expect(presenter.activeCardId).toBe("exp-call-1");
    expect(fake.droppedOcr()).toBeGreaterThanOrEqual(1);
    expect(fake.ops.some((op) => op.startsWith("quit#"))).toBe(false);

    // Governance/budget untouched by explicit card; preview suppressed returns { shown: false }.
    const state = await service.state();
    expect(state.todayStats.shownCount).toBe(0);
    expect(
      await service.previewFileCard({ variant: "file", allowAutoPaste: false })
    ).toEqual({ shown: false });

    // Closing the last explicit card when proactivity is not holding the host immediately quits host.
    fake.emit(0, { type: "closed", cardId: wire1, reason: "timeout" });
    expect(presenter.hostRunning).toBe(false);
    expect(fake.ops).toContain("quit#1");
  });

  it("clears computer_use explicit surface on ProactivityService stop so explicit cards are never stuck", async () => {
    const fake = makeFakeHostFactory();
    const presenter = new FileCardPresenter({ createCardHost: fake.createCardHost });
    const { service } = makeProactivityService(presenter);

    presenter.arbiter.setExplicit("computer_use", true);
    expect(presenter.showExplicit(sampleCard("blocked"))).toBe(false);

    await service.close();
    expect(presenter.arbiter.explicitActive).toBe(false);
    expect(presenter.showExplicit(sampleCard("unblocked"))).toBe(true);
  });

  it("suppresses and hides explicit card when another explicit surface activates", () => {
    const fake = makeFakeHostFactory();
    const presenter = new FileCardPresenter({ createCardHost: fake.createCardHost });
    const events: FileCardSlotEvent[] = [];

    expect(presenter.showExplicit(sampleCard("exp-1"), (e) => events.push(e))).toBe(
      true
    );
    const wire1 = fake.wireIds.at(-1)!;
    presenter.arbiter.setExplicit("airdrop", true);

    expect(presenter.activeCardId).toBeUndefined();
    expect(presenter.arbiter.explicitFileCardVisible).toBe(false);
    expect(fake.ops).toContain(`hide#1:${wire1}:imm`);
    expect(events).toEqual([
      { type: "closed", cardId: "exp-1", reason: "explicit_surface" },
    ]);
    expect(presenter.hostRunning).toBe(false);

    expect(presenter.showExplicit(sampleCard("exp-2"))).toBe(false);
    presenter.arbiter.setExplicit("airdrop", false);
    expect(presenter.showExplicit(sampleCard("exp-2"))).toBe(true);
  });

  it("delivers single terminal callback, prevents same-gen reused cardId cross-close, and releases arbiter on host crash", () => {
    const fake = makeFakeHostFactory();
    const presenter = new FileCardPresenter({ createCardHost: fake.createCardHost });
    const events1: FileCardSlotEvent[] = [];
    const events2: FileCardSlotEvent[] = [];

    expect(presenter.showExplicit(sampleCard("same-id"), (e) => events1.push(e))).toBe(
      true
    );
    const wire1 = fake.wireIds.at(-1)!;
    expect(presenter.showExplicit(sampleCard("same-id"), (e) => events2.push(e))).toBe(
      true
    );
    const wire2 = fake.wireIds.at(-1)!;
    expect(wire2).not.toBe(wire1);

    expect(events1).toEqual([
      { type: "closed", cardId: "same-id", reason: "replaced" },
    ]);

    // Delayed closed/skipped for wire1 (even with same external cardId!) must NOT clear wire2.
    fake.emit(0, { type: "closed", cardId: wire1, reason: "timeout" });
    fake.emit(0, { type: "skipped", cardId: wire1, reason: "occluded" });
    expect(presenter.activeCardId).toBe("same-id");
    expect(presenter.arbiter.explicitFileCardVisible).toBe(true);
    expect(events1).toHaveLength(1);
    expect(events2).toEqual([]);

    // Host crash notifies current owner and releases arbiter.
    fake.emit(0, { type: "exited" });
    expect(presenter.activeCardId).toBeUndefined();
    expect(presenter.arbiter.explicitFileCardVisible).toBe(false);
    expect(events2).toEqual([{ type: "exited" }]);

    // New host generation spawns cleanly; stale gen-1 events are ignored.
    const events3: FileCardSlotEvent[] = [];
    expect(presenter.showExplicit(sampleCard("exp-3"), (e) => events3.push(e))).toBe(
      true
    );
    const wire3 = fake.wireIds.at(-1)!;
    fake.emit(0, { type: "closed", cardId: wire3, reason: "stale_gen" });
    expect(presenter.activeCardId).toBe("exp-3");
    expect(events3).toEqual([]);
  });

  it("refuses new explicit card while dragging without hiding active card, then allows replacement after drag ends", () => {
    const fake = makeFakeHostFactory();
    const presenter = new FileCardPresenter({ createCardHost: fake.createCardHost });
    const eventsA: FileCardSlotEvent[] = [];
    const eventsB: FileCardSlotEvent[] = [];
    const eventsC: FileCardSlotEvent[] = [];

    expect(presenter.showExplicit(sampleCard("A"), (e) => eventsA.push(e))).toBe(true);
    const wireA = fake.wireIds.at(-1)!;
    fake.emit(0, { type: "action", cardId: wireA, action: "drag_started" });

    // While A is dragging: showExplicit(B) returns false, no hide sent, B not cached.
    const opsBefore = fake.ops.length;
    expect(presenter.showExplicit(sampleCard("B"), (e) => eventsB.push(e))).toBe(false);
    expect(fake.ops).toHaveLength(opsBefore);
    expect(presenter.activeCardId).toBe("A");
    expect(eventsB).toEqual([]);

    // Drag finishes -> A stays active until replaced; showExplicit(C) succeeds and A gets single "replaced".
    fake.emit(0, { type: "action", cardId: wireA, action: "drag_completed" });
    expect(presenter.activeCardId).toBe("A");
    expect(presenter.showExplicit(sampleCard("C"), (e) => eventsC.push(e))).toBe(true);
    expect(presenter.activeCardId).toBe("C");
    expect(eventsA).toContainEqual({ type: "closed", cardId: "A", reason: "replaced" });
    expect(eventsB).toEqual([]);

    // Same for drag_cancelled: drag_started -> refused -> drag_cancelled -> replacement succeeds.
    const wireC = fake.wireIds.at(-1)!;
    fake.emit(0, { type: "action", cardId: wireC, action: "drag_started" });
    expect(presenter.showExplicit(sampleCard("D"))).toBe(false);
    fake.emit(0, { type: "action", cardId: wireC, action: "drag_cancelled" });
    expect(presenter.showExplicit(sampleCard("D"))).toBe(true);
    expect(presenter.activeCardId).toBe("D");
    expect(eventsC).toContainEqual({ type: "closed", cardId: "C", reason: "replaced" });
  });

  it("prevents explicit hide from killing an active proactivity card", () => {
    const fake = makeFakeHostFactory();
    const presenter = new FileCardPresenter({ createCardHost: fake.createCardHost });
    expect(presenter.showProactive(sampleCard("pf-1"))).toBe(true);
    expect(presenter.hide("explicit", "pf-1", { immediate: true })).toBe(false);
    expect(presenter.hideExplicit("pf-1")).toBe(false);
    expect(presenter.activeOwner).toBe("proactivity");
    expect(presenter.activeCardId).toBe("pf-1");
  });

  it("keeps explicit wire IDs compact (<128 chars) through real FileCardHostBridge Zod validation for 128-char external cardIds", () => {
    const written: string[] = [];
    let emitLine: ((line: string) => void) | undefined;
    const presenter = new FileCardPresenter({
      createCardHost: (onEvent) =>
        new FileCardHostBridge({
          executablePath: "/fake/ProactiveFileCardHost",
          onEvent,
          spawnHost: (): FileCardHostProcess => ({
            write: (line) => written.push(line),
            onLine: (fn) => void (emitLine = fn),
            onExit: () => undefined,
            kill: () => undefined,
          }),
        }),
    });
    const longId = "x".repeat(128);
    const events: FileCardSlotEvent[] = [];
    expect(presenter.showExplicit(sampleCard(longId), (e) => events.push(e))).toBe(
      true
    );
    emitLine?.(JSON.stringify({ type: "ready" }));
    const shownCmd = JSON.parse(written[0]!) as { cardId: string };
    expect(shownCmd.cardId).toBe("exp:1");
    expect(shownCmd.cardId.length).toBeLessThan(128);

    emitLine?.(JSON.stringify({ type: "shown", cardId: shownCmd.cardId }));
    emitLine?.(
      JSON.stringify({ type: "closed", cardId: shownCmd.cardId, reason: "timeout" })
    );
    expect(events).toEqual([
      { type: "shown", cardId: longId },
      { type: "closed", cardId: longId, reason: "timeout" },
    ]);
    expect(presenter.hostRunning).toBe(false);
  });

  it("commits state before callbacks on replace, closed, hideExplicit (default cancelled), and quit", () => {
    const fake = makeFakeHostFactory();
    const presenter = new FileCardPresenter({ createCardHost: fake.createCardHost });
    const log: string[] = [];

    // Re-entrant showExplicit(E3) inside E1's replaced callback.
    expect(
      presenter.showExplicit(sampleCard("E1"), (e) => {
        log.push(`E1:${e.type}:${e.type === "closed" ? e.reason : ""}`);
        if (e.type === "closed" && e.reason === "replaced") {
          presenter.showExplicit(sampleCard("E3"), (e3) =>
            log.push(`E3:${e3.type}:${e3.type === "closed" ? e3.reason : ""}`)
          );
        }
      })
    ).toBe(true);
    expect(
      presenter.showExplicit(sampleCard("E2"), (e2) =>
        log.push(`E2:${e2.type}:${e2.type === "closed" ? e2.reason : ""}`)
      )
    ).toBe(true);
    expect(presenter.activeCardId).toBe("E3");
    expect(log).toEqual(["E1:closed:replaced", "E2:closed:replaced"]);

    // hideExplicit(id) without reason still emits default "cancelled".
    expect(presenter.hideExplicit("E3")).toBe(true);
    expect(log).toContain("E3:closed:cancelled");
    expect(presenter.hostRunning).toBe(false);

    // Re-entrant showExplicit(E5) inside E4's host closed callback keeps E5 alive (maybeQuitIdleHost already ran).
    expect(
      presenter.showExplicit(sampleCard("E4"), (e) => {
        if (e.type === "closed") presenter.showExplicit(sampleCard("E5"));
      })
    ).toBe(true);
    const wireE4 = fake.wireIds.at(-1)!;
    fake.emit(1, { type: "closed", cardId: wireE4, reason: "timeout" });
    expect(presenter.activeCardId).toBe("E5");
    expect(presenter.hostRunning).toBe(true);

    // Re-entrant showExplicit inside quit() callback is rejected cleanly.
    let reentered: boolean | undefined;
    expect(
      presenter.showExplicit(sampleCard("Q1"), (e) => {
        if (e.type === "closed" && e.reason === "quit")
          reentered = presenter.showExplicit(sampleCard("Q2"));
      })
    ).toBe(true);
    presenter.quit();
    expect(reentered).toBe(false);
    expect(presenter.hostRunning).toBe(false);
  });
});
