import { describe, expect, it } from "vitest";

import type { HotFileStat } from "../hot-file-pool";
import {
  attachmentAppeared,
  DEFAULT_PASTE_ADAPTERS,
  SafePaster,
  verifiedPasteAdapter,
  type PasteAdapter,
  type PasteSensor,
  type ShownCardBinding,
} from "../safe-paste-and-toctou";
import type { SensorFocus } from "../sensor-protocol";
import { focus, HOME, testClock } from "./fakes";

const adapter: PasteAdapter = {
  bundleId: "com.apple.MobileSMS",
  appName: "Messages",
  verified: true,
  verifiedComposerRole: "AXTextArea",
  draftConfirmed: attachmentAppeared,
};
const stat: HotFileStat = { inodeKey: "1:2", mtimeMs: 10 };

function card(overrides: Partial<ShownCardBinding> = {}): ShownCardBinding {
  return {
    cardId: "c1",
    path: `${HOME}/Desktop/shot.png`,
    fileName: "shot.png",
    stat,
    scopeKey: "scope",
    windowId: 42,
    pid: 501,
    appBundleId: "com.apple.MobileSMS",
    elementHash: 7001,
    clipboardChangeCount: 7,
    focusAtShow: focus("发截图"),
    ...overrides,
  };
}

function fakeSensor({
  samples,
  changeCount = 7,
  userCopiesDuringPaste = false,
}: {
  samples: (SensorFocus | null)[];
  changeCount?: number;
  userCopiesDuringPaste?: boolean;
}) {
  const calls: string[] = [];
  let count = changeCount;
  const sensor: PasteSensor = {
    sample: async () => samples.shift() ?? null,
    pasteFile: async (args) => {
      calls.push(`paste:${args.expectedChangeCount}:${args.expectedElementHash}`);
      count += 1;
      const written = count;
      if (userCopiesDuringPaste) count += 1;
      return {
        type: "paste_result",
        requestId: "r1",
        status: "posted",
        reason: null,
        snapshotId: "s1",
        writtenChangeCount: written,
      };
    },
    restoreClipboard: async (snapshotId) => {
      calls.push(`restore:${snapshotId}`);
      return true;
    },
    discardClipboard: (snapshotId) => {
      calls.push(`discard:${snapshotId}`);
    },
    clipboardChangeCount: () => count,
  };
  return { sensor, calls };
}

function paster(sensor: PasteSensor, fileStat: HotFileStat | null = stat) {
  const clock = testClock();
  return {
    clock,
    paster: new SafePaster({
      clock,
      sensor,
      statProbe: async () => fileStat,
      scopeKeyOf: () => "scope",
    }),
  };
}

/** Moves the clock in 250 ms steps until `work` settles (the paste's whole window is 1.5 s). */
async function run(clock: ReturnType<typeof testClock>, work: Promise<unknown>) {
  const state = { done: false };
  void work.finally(() => {
    state.done = true;
  });
  for (let step = 0; step < 40 && !state.done; step++)
    await clock.advanceTo(clock.now() + 250);
  return work;
}

describe("SafePaster", () => {
  it("never touches the clipboard when the file was swapped behind the card", async () => {
    const { sensor, calls } = fakeSensor({ samples: [focus("发截图")] });
    const { clock, paster: p } = paster(sensor, { inodeKey: "9:9", mtimeMs: 10 });
    expect(await run(clock, p.attach(card(), adapter))).toEqual({
      status: "downgraded",
      failures: ["file_changed"],
    });
    expect(calls).toEqual([]);
  });

  it("never pastes after the person copied something else or moved to another window", async () => {
    const copied = fakeSensor({ samples: [focus("发截图")], changeCount: 8 });
    const a = paster(copied.sensor);
    expect(await run(a.clock, a.paster.attach(card(), adapter))).toMatchObject({
      status: "downgraded",
      failures: ["clipboard_changed"],
    });
    const moved = fakeSensor({ samples: [focus("发截图", { windowId: 43 })] });
    const b = paster(moved.sensor);
    expect(await run(b.clock, b.paster.attach(card(), adapter))).toMatchObject({
      status: "downgraded",
    });
    expect([...copied.calls, ...moved.calls]).toEqual([]);
  });

  it("restores the clipboard only once the draft shows the file", async () => {
    const { sensor, calls } = fakeSensor({
      samples: [focus("发截图"), focus("发截图"), focus("发截图￼")],
    });
    const { clock, paster: p } = paster(sensor);
    expect(await run(clock, p.attach(card(), adapter))).toEqual({
      status: "pasted",
      clipboardRestored: true,
    });
    expect(calls).toEqual(["paste:7:7001", "restore:s1"]);
  });

  it("leaves the clipboard when a slow app never confirms or the person copies meanwhile", async () => {
    const slow = fakeSensor({
      samples: [focus("发截图"), ...Array(8).fill(focus("发截图"))],
    });
    const a = paster(slow.sensor);
    expect(await run(a.clock, a.paster.attach(card(), adapter))).toEqual({
      status: "pasted",
      clipboardRestored: false,
    });
    expect(slow.calls).toEqual(["paste:7:7001", "discard:s1"]);

    const busy = fakeSensor({
      samples: [focus("发截图"), focus("发截图￼")],
      userCopiesDuringPaste: true,
    });
    const b = paster(busy.sensor);
    expect(await run(b.clock, b.paster.attach(card(), adapter))).toEqual({
      status: "pasted",
      clipboardRestored: false,
    });
    expect(busy.calls).toEqual(["paste:7:7001", "discard:s1"]);
  });

  it("restores after the settle window when restoreAfterSettle is set, unless the person copied meanwhile", async () => {
    const settleAdapter: PasteAdapter = { ...adapter, restoreAfterSettle: true };
    const quiet = fakeSensor({
      samples: [focus("发截图"), ...Array(8).fill(focus("发截图"))],
    });
    const a = paster(quiet.sensor);
    expect(
      await run(
        a.clock,
        a.paster.attach(card(), settleAdapter, {
          onPosted: () => quiet.calls.push("onPosted"),
        })
      )
    ).toEqual({
      status: "pasted",
      clipboardRestored: true,
    });
    expect(quiet.calls).toEqual(["paste:7:7001", "onPosted", "restore:s1"]);

    const busy = fakeSensor({
      samples: [focus("发截图"), ...Array(8).fill(focus("发截图"))],
      userCopiesDuringPaste: true,
    });
    const b = paster(busy.sensor);
    expect(await run(b.clock, b.paster.attach(card(), settleAdapter))).toEqual({
      status: "pasted",
      clipboardRestored: false,
    });
    expect(busy.calls).toEqual(["paste:7:7001", "discard:s1"]);
  });

  it("never pastes into another input of the same window and title", async () => {
    const { sensor, calls } = fakeSensor({
      samples: [focus("发截图", { elementHash: 9009 })],
    });
    const { clock, paster: p } = paster(sensor);
    expect(await run(clock, p.attach(card(), adapter))).toMatchObject({
      status: "downgraded",
    });
    expect(calls).toEqual([]);
  });
});

describe("verifiedPasteAdapter", () => {
  it("covers only the verified app, composer role and version range", () => {
    const ranged = { ...adapter, minVersion: "1.2", maxVersion: "1.9.9" };
    const target = { bundleId: "com.apple.MobileSMS", role: "AXTextArea" };
    expect(verifiedPasteAdapter([ranged], { ...target, version: "1.5" })).toBe(ranged);
    expect(
      verifiedPasteAdapter([ranged], { ...target, version: "2.0" })
    ).toBeUndefined();
    expect(verifiedPasteAdapter([ranged], target)).toBeUndefined();
    expect(
      verifiedPasteAdapter([adapter], { ...target, role: "AXTextField" })
    ).toBeUndefined();
    for (const bundleId of [
      "com.tinyspeck.slackmacgap",
      "com.tencent.xinWeChat",
      "com.electron.lark",
      "com.bytedance.macos.feishu",
      "com.larksuite.larkApp",
      "com.larksuite.macos.lark",
      "com.apple.MobileSMS",
      "ru.keepcoder.Telegram",
      "com.hnc.Discord",
      "net.whatsapp.WhatsApp",
    ]) {
      for (const role of ["AXTextArea", "AXTextField"]) {
        expect(
          verifiedPasteAdapter(DEFAULT_PASTE_ADAPTERS, { bundleId, role })
        ).toMatchObject({ bundleId, verified: true, restoreAfterSettle: true });
      }
    }
    expect(
      verifiedPasteAdapter(DEFAULT_PASTE_ADAPTERS, {
        bundleId: "com.apple.mail",
        role: "AXTextArea",
      })
    ).toBeUndefined();
  });
});
