// The silent PRD's memory-only preview (D6, REQ-R-02..04): its lease, never hot-swapped text, the close-without-Apply
// discard with its 10-second undo, and the atomic save of the revision the person sees.
import { mkdtemp, readdir, readFile, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
  PROACTIVE_DEMO_HTML_MAX_BYTES,
  PROACTIVE_IMAGE_MAX_BYTES,
  proactiveDraftPreviewSchema,
  type ProactiveDraftPreviewState,
  type ProactiveImageMime,
} from "@comma/native-bridge";
import { describe, expect, it } from "vitest";

import { proxyCommaApiRequest, type CommaApiCredentialAuthority } from "../../protocol";
import { ManualMainClock } from "../../test-clock";
import { AuthEpochFence } from "../anchor-trigger";
import {
  EphemeralPreviewManager,
  extractMarkdownUrls,
  LEASE_RENEW_AHEAD_MS,
  nodeAtomicFs,
  type AtomicFs,
} from "../ephemeral-preview-manager";
import { createProactiveApi } from "../proactive-api";
import { draft, FakeProactiveApi, ok, PENDING, refused } from "./proactive-fakes";

async function preview({
  savePath = null,
  fs,
  choose,
  open = true,
}: {
  savePath?: string | null;
  fs?: AtomicFs;
  /** The save dialog, when the test answers it itself. */
  choose?: () => Promise<string | null>;
  /** Open the draft before the test starts. */
  open?: boolean;
} = {}) {
  const clock = new ManualMainClock();
  const fake = new FakeProactiveApi();
  const fence = new AuthEpochFence();
  const states: ProactiveDraftPreviewState[] = [];
  const opened: string[] = [];
  /** The preview window's opens and closes, in order. */
  const windows: ("open" | "close")[] = [];
  let workspace = "ws-1";
  const manager = new EphemeralPreviewManager({
    clock,
    api: fake.api,
    fence,
    isCurrentWorkspace: (id) => id === workspace,
    publish: (state) => states.push(state),
    chooseSavePath: choose ?? (async () => savePath),
    openExternal: async (url) => void opened.push(url),
    ...(fs ? { fs } : {}),
    tempSuffix: () => "t1",
    openWindow: () => windows.push("open"),
    closeWindow: () => windows.push("close"),
  });
  const shown = draft(clock.now());
  if (open) {
    fake.queue("preview", ok(shown));
    await manager.previewDraft({ workspaceId: "ws-1", draftId: "draft-1" });
  }
  return {
    clock,
    fake,
    fence,
    states,
    opened,
    manager,
    shown,
    windows,
    switchWorkspace: (id: string) => (workspace = id),
  };
}

describe("the preview's lease", () => {
  it("renews the revision on screen before its lease ends and never swaps the text being read", async () => {
    const t = await preview();
    const renewAt = t.shown.validUntilMs - LEASE_RENEW_AHEAD_MS;
    // The discussion moved on (new evidence), the revision is the same.
    t.fake.queue(
      "preview",
      ok(
        draft(renewAt, {
          evidenceRev: "ev-2",
          bodyMarkdown: "# Rewritten from newer discussion\n",
        })
      )
    );
    await t.clock.advanceTo(renewAt);
    expect(t.fake.called("preview")).toHaveLength(2);
    expect(t.fake.called("preview")[1]!.args).toEqual(["ws-1", "draft-1", 1]);
    const state = t.manager.state();
    expect(state.status).toBe("open");
    expect(state.preview?.bodyMarkdown).toBe(t.shown.bodyMarkdown);
    expect(state.preview?.draftRev).toBe(1);
    expect(state.preview?.discussionUpdated).toBe(true);
    expect(state.lease?.validUntilMs).toBe(renewAt + 60_000);
  });

  it.each([
    ["revoked", refused(403, "consent_revoked")],
    ["gone", refused(404, "draft_unavailable")],
    ["unverifiable", refused(503, "permission_unverifiable", true)],
    ["offline", refused(0, "network", true)],
  ])(
    "a renewal that finds the draft %s clears it from memory",
    async (_why, answer) => {
      const t = await preview();
      t.fake.queue("preview", answer);
      await t.clock.advanceTo(t.shown.validUntilMs - LEASE_RENEW_AHEAD_MS);
      expect(t.manager.shown).toBeUndefined();
      expect(t.manager.state()).toMatchObject({
        status: "error",
        errorCode: answer.ok ? "" : answer.errorCode,
      });
      expect(JSON.stringify(t.manager.state())).not.toContain("API fix");
    }
  );

  it("a lease that ends before its renewal answers clears the preview", async () => {
    const t = await preview();
    t.fake.queue("preview", PENDING);
    await t.clock.advanceTo(t.shown.validUntilMs);
    expect(t.manager.shown).toBeUndefined();
    expect(t.manager.state()).toMatchObject({ status: "error" });
    expect(t.fake.called("preview").at(-1)!.signal.aborted).toBe(true);
  });

  it("another epoch clears it with no request", async () => {
    const t = await preview();
    t.fence.bump();
    t.manager.reset();
    expect(t.manager.state()).toEqual({ status: "none" });
    await t.clock.advanceTo(t.shown.validUntilMs + 1);
    expect(t.fake.calls.map((call) => call.method)).toEqual(["preview"]);
  });
});

describe("closing without Apply", () => {
  it("clears the text at once, discards the draft, and offers its undo for 10 seconds", async () => {
    const t = await preview();
    t.fake.queue("discard", PENDING);
    const closing = t.manager.closeWithoutApply();
    // Gone from memory before the server answers.
    expect(t.manager.shown).toBeUndefined();
    expect(t.manager.state().preview).toBeUndefined();
    t.fake
      .called("discard")[0]!
      .answer(
        ok({ rowGeneration: 4, burnAtMs: t.clock.now() + 10_000, undoWindowMs: 10_000 })
      );
    await closing;
    expect(t.fake.called("discard")[0]!.args).toEqual(["ws-1", "draft-1", 1]);
    // The undo is the rows' (the window's state never carries it).
    expect(t.manager.state()).toEqual({ status: "none" });
    expect(t.manager.undoBanner).toEqual({
      draftId: "draft-1",
      draftRev: 1,
      rowGeneration: 4,
      expiresAtMs: t.clock.now() + 10_000,
    });
    t.fake.queue("undoDiscard", ok(null));
    expect(
      await t.manager.undoDiscardDraft({
        workspaceId: "ws-1",
        draftId: "draft-1",
        rowGeneration: 4,
      })
    ).toEqual({ ok: true });
    expect(t.fake.called("undoDiscard")[0]!.args).toEqual(["ws-1", "draft-1", 4]);
    expect(t.manager.undoBanner).toBeUndefined();
  });

  it("the undo leaves by itself after its window", async () => {
    const t = await preview();
    t.fake.queue(
      "discard",
      ok({ rowGeneration: 4, burnAtMs: t.clock.now() + 10_000, undoWindowMs: 10_000 })
    );
    await t.manager.closeWithoutApply();
    expect(t.manager.undoBanner).toBeDefined();
    await t.clock.advanceTo(t.clock.now() + 10_000);
    expect(t.manager.undoBanner).toBeUndefined();
  });
});

function folder() {
  return mkdtemp(join(tmpdir(), "prd-"));
}

describe("saving prd.md", () => {
  it("writes the revision the person sees, atomically, and burns the draft when asked", async () => {
    const dir = await folder();
    const path = join(dir, "prd.md");
    const t = await preview({ savePath: path });
    t.fake.queue("preview", ok(t.shown));
    t.fake.queue("applySaveLocalAck", ok(null));
    const saved = await t.manager.saveDraftLocal({
      workspaceId: "ws-1",
      draftId: "draft-1",
      draftRev: 1,
      suggestedFileName: "API fix",
      burnAfterSave: true,
    });
    expect(saved).toEqual({ ok: true, savedPath: path });
    expect(await readFile(path, "utf8")).toBe(t.shown.bodyMarkdown);
    expect(await readdir(dir)).toEqual(["prd.md"]);
    expect(t.fake.called("applySaveLocalAck")[0]!.args[0]).toEqual({
      workspaceId: "ws-1",
      mailKey: "mail-1",
      draftId: "draft-1",
      draftRev: 1,
      intentEpoch: "ie-1",
      burnAfterSave: true,
    });
    expect(t.manager.shown).toBeUndefined();
  });

  it("a cancelled dialog is no success and keeps the draft", async () => {
    const t = await preview({ savePath: null });
    expect(
      await t.manager.saveDraftLocal({
        workspaceId: "ws-1",
        draftId: "draft-1",
        draftRev: 1,
        suggestedFileName: "prd.md",
        burnAfterSave: true,
      })
    ).toEqual({ ok: false, canceled: true });
    expect(t.fake.calls.map((call) => call.method)).toEqual(["preview"]);
    expect(t.manager.shown?.draftId).toBe("draft-1");
  });

  it("a full disk is no success: the person's file stays as it was, no temporary file is left, the draft stays", async () => {
    const dir = await folder();
    const path = join(dir, "prd.md");
    await writeFile(path, "the person's own notes");
    const fullDisk: AtomicFs = {
      ...nodeAtomicFs,
      write: async () => {
        throw Object.assign(new Error("no space"), { code: "ENOSPC" });
      },
    };
    const t = await preview({ savePath: path, fs: fullDisk });
    t.fake.queue("preview", ok(t.shown));
    expect(
      await t.manager.saveDraftLocal({
        workspaceId: "ws-1",
        draftId: "draft-1",
        draftRev: 1,
        suggestedFileName: "prd.md",
        burnAfterSave: true,
      })
    ).toEqual({ ok: false, errorCode: "disk_full" });
    expect(await readFile(path, "utf8")).toBe("the person's own notes");
    expect(await readdir(dir)).toEqual(["prd.md"]);
    expect(t.fake.calls.map((call) => call.method)).toEqual(["preview", "preview"]);
  });

  it("a draft that expires while it is written is no success and is not renamed into place", async () => {
    const dir = await folder();
    const path = join(dir, "prd.md");
    let clock: ManualMainClock | undefined;
    let expiresAtMs = 0;
    const slowDisk: AtomicFs = {
      ...nodeAtomicFs,
      fsync: async (fd) => {
        // The disk is slow: the draft's TTL passes during the fsync.
        await clock!.advanceTo(expiresAtMs);
        return nodeAtomicFs.fsync(fd);
      },
    };
    const t = await preview({ savePath: path, fs: slowDisk });
    t.fake.queue("preview", ok(t.shown));
    clock = t.clock;
    expiresAtMs = t.shown.expiresAtMs;
    expect(
      await t.manager.saveDraftLocal({
        workspaceId: "ws-1",
        draftId: "draft-1",
        draftRev: 1,
        suggestedFileName: "prd.md",
        burnAfterSave: true,
      })
    ).toEqual({ ok: false, errorCode: "draft_expired" });
    expect(await readdir(dir)).toEqual([]);
    expect(t.fake.called("applySaveLocalAck")).toEqual([]);
    expect(t.fake.called("discard")).toEqual([]);
  });

  it("saves only the revision on screen", async () => {
    const t = await preview({ savePath: "/never" });
    expect(
      await t.manager.saveDraftLocal({
        workspaceId: "ws-1",
        draftId: "draft-1",
        draftRev: 2,
        suggestedFileName: "prd.md",
        burnAfterSave: false,
      })
    ).toEqual({ ok: false, errorCode: "draft_rev_mismatch" });
  });

  it("a saved file whose burn does not get through is still saved", async () => {
    const dir = await folder();
    const t = await preview({ savePath: join(dir, "prd.md") });
    t.fake.queue("preview", ok(t.shown));
    t.fake.queue("applySaveLocalAck", refused(0, "network", true));
    expect(
      await t.manager.saveDraftLocal({
        workspaceId: "ws-1",
        draftId: "draft-1",
        draftRev: 1,
        suggestedFileName: "prd.md",
        burnAfterSave: true,
      })
    ).toEqual({ ok: true, savedPath: join(dir, "prd.md"), errorCode: "ack_failed" });
  });
});

describe("source links", () => {
  it("opens only the preview's own https links, on request", async () => {
    const t = await preview();
    const source = "https://acme.slack.com/archives/C0123ABCD/p1700000000123456";
    expect(await t.manager.openExternalSource({ url: source })).toEqual({ ok: true });
    expect(
      await t.manager.openExternalSource({ url: "https://attacker.example/elsewhere" })
    ).toEqual({ ok: false });
    expect(
      await t.manager.openExternalSource({
        url: "http://acme.slack.com/archives/C0123ABCD",
      })
    ).toEqual({ ok: false });
    expect(await t.manager.openExternalSource({ url: "javascript:alert(1)" })).toEqual({
      ok: false,
    });
    expect(t.opened).toEqual([source]);
  });

  it("refuses a workspace that is no longer the current one", async () => {
    const t = await preview();
    t.switchWorkspace("ws-2");
    expect(
      await t.manager.previewDraft({ workspaceId: "ws-1", draftId: "draft-1" })
    ).toEqual({ ok: false, errorCode: "stale_workspace" });
  });
});

describe("Astra R1 regressions", () => {
  it("a lease lost while the save dialog is up writes nothing and acknowledges nothing", async () => {
    const dir = await folder();
    const path = join(dir, "prd.md");
    let answer: ((path: string | null) => void) | undefined;
    const t = await preview({
      choose: () => new Promise((resolve) => (answer = resolve)),
    });
    const saving = t.manager.saveDraftLocal({
      workspaceId: "ws-1",
      draftId: "draft-1",
      draftRev: 1,
      suggestedFileName: "prd.md",
      burnAfterSave: true,
    });
    // While the dialog is up the renewal is refused: the preview and its lease are gone.
    t.fake.queue("preview", refused(403, "consent_revoked"));
    await t.clock.advanceTo(t.shown.validUntilMs - LEASE_RENEW_AHEAD_MS);
    expect(t.manager.shown).toBeUndefined();
    answer!(path);
    expect(await saving).toEqual({ ok: false, errorCode: "lease_expired" });
    expect(await readdir(dir)).toEqual([]);
    expect(t.fake.called("applySaveLocalAck")).toEqual([]);
  });

  it("a preview closed while it loads opens nothing when its answer comes, and is discarded with its revision", async () => {
    const t = await preview({ open: false });
    t.fake.queue("preview", PENDING);
    const loading = t.manager.previewDraft({ workspaceId: "ws-1", draftId: "draft-1" });
    t.fake.queue(
      "discard",
      ok({ rowGeneration: 2, burnAtMs: t.clock.now() + 10_000, undoWindowMs: 10_000 })
    );
    await t.manager.closeWithoutApply();
    // The revision was not known: the discard waits for the answer, which opens nothing.
    expect(t.fake.called("discard")).toEqual([]);
    t.fake.called("preview")[0]!.answer(ok(t.shown));
    expect(await loading).toEqual({ ok: false, errorCode: "closed" });
    await t.clock.advanceTo(t.clock.now());
    expect(t.manager.shown).toBeUndefined();
    expect(JSON.stringify(t.manager.state())).not.toContain("API fix");
    expect(t.fake.called("discard")[0]!.args).toEqual(["ws-1", "draft-1", 1]);
    // No lease runs for it.
    await t.clock.advanceTo(t.shown.validUntilMs + 1);
    expect(t.fake.called("preview")).toHaveLength(1);
  });

  it("with its revision known, closing while it loads aborts the read and discards at once", async () => {
    const t = await preview({ open: false });
    t.fake.queue("preview", PENDING);
    const loading = t.manager.previewDraft({
      workspaceId: "ws-1",
      draftId: "draft-1",
      draftRev: 3,
    });
    t.fake.queue(
      "discard",
      ok({ rowGeneration: 2, burnAtMs: t.clock.now() + 10_000, undoWindowMs: 10_000 })
    );
    await t.manager.closeWithoutApply();
    expect(t.fake.called("preview")[0]!.signal.aborted).toBe(true);
    expect(t.fake.called("discard")[0]!.args).toEqual(["ws-1", "draft-1", 3]);
    expect(await loading).toEqual({ ok: false, errorCode: "closed" });
    expect(t.manager.shown).toBeUndefined();
  });

  it("a discard that did not get through is sent again once the network is back, and the text stays gone", async () => {
    const t = await preview();
    t.fake.queue("discard", refused(0, "network", true));
    await t.manager.closeWithoutApply();
    expect(t.manager.shown).toBeUndefined();
    expect(t.manager.pendingDiscards).toEqual([
      { workspaceId: "ws-1", draftId: "draft-1", draftRev: 1, epoch: t.fence.epoch },
    ]);
    // Still offline: kept.
    t.fake.queue("discard", refused(0, "network", true));
    await t.manager.flushPendingDiscards();
    expect(t.manager.pendingDiscards).toHaveLength(1);
    // Back online.
    t.fake.queue(
      "discard",
      ok({ rowGeneration: 2, burnAtMs: t.clock.now() + 10_000, undoWindowMs: 10_000 })
    );
    await t.manager.flushPendingDiscards();
    expect(t.fake.called("discard").map((call) => call.args)).toEqual([
      ["ws-1", "draft-1", 1],
      ["ws-1", "draft-1", 1],
      ["ws-1", "draft-1", 1],
    ]);
    expect(t.manager.pendingDiscards).toEqual([]);
    expect(t.manager.shown).toBeUndefined();
    expect(t.manager.state().preview).toBeUndefined();
  });

  it("another epoch drops the discards still to send", async () => {
    const t = await preview();
    t.fake.queue("discard", refused(0, "network", true));
    await t.manager.closeWithoutApply();
    t.fence.bump();
    t.manager.reset();
    expect(t.manager.pendingDiscards).toEqual([]);
  });
});

describe("Astra R3: the manager's preview is the window's", () => {
  it.each([
    ["a newer revision", ok(draft(0, { draftRev: 2 }))],
    ["409 draft_rev_changed", refused(409, "draft_rev_changed")],
  ])(
    "a renewal that answers %s ends the revision on screen: no text, no lease, no window",
    async (_why, answer) => {
      const t = await preview();
      expect(t.windows).toEqual(["open"]);
      t.fake.queue("preview", answer);
      await t.clock.advanceTo(t.shown.validUntilMs - LEASE_RENEW_AHEAD_MS);
      expect(t.manager.shown).toBeUndefined();
      expect(t.manager.state().preview).toBeUndefined();
      expect(t.windows).toEqual(["open", "close"]);
      // No lease runs on for rev 1.
      await t.clock.advanceTo(t.shown.validUntilMs * 2);
      expect(t.fake.called("preview")).toHaveLength(2);
    }
  );

  it("a draft whose lease has ended when it arrives is not shown and its text is not answered", async () => {
    const t = await preview({ open: false });
    t.fake.queue("preview", ok(draft(t.clock.now() - 120_000)));
    expect(
      await t.manager.previewDraft({ workspaceId: "ws-1", draftId: "draft-1" })
    ).toEqual({ ok: false, errorCode: "lease_expired" });
    expect(t.manager.shown).toBeUndefined();
    expect(JSON.stringify(t.manager.state())).not.toContain("API fix");
    expect(t.windows).toEqual(["open", "close"]);
  });

  it("ending a draft that is no longer shown leaves the one shown as it is", async () => {
    const t = await preview();
    t.fake.queue("preview", ok(draft(t.clock.now(), { draftId: "draft-b" })));
    await t.manager.previewDraft({ workspaceId: "ws-1", draftId: "draft-b" });
    t.manager.applied("draft-1");
    t.manager.savedAndBurned("draft-1");
    expect(t.manager.shown?.draftId).toBe("draft-b");
    expect(t.windows).not.toContain("close");
    t.manager.applied("draft-b");
    expect(t.manager.shown).toBeUndefined();
    expect(t.windows.at(-1)).toBe("close");
  });
});

describe("Astra R4: a revision moved on elsewhere, and an undo that ends with the burn", () => {
  it("a revision another device made is never discarded from here", async () => {
    const t = await preview();
    t.fake.queue("discard", refused(409, "draft_rev_changed"));
    await t.manager.closeWithoutApply();
    await t.clock.advanceTo(t.clock.now());
    expect(t.fake.called("discard").map((call) => call.args)).toEqual([
      ["ws-1", "draft-1", 1],
    ]);
  });

  it("an undo lasts until the server's burn: a late answer leaves less, one after it none", async () => {
    const t = await preview();
    const t0 = t.clock.now();
    t.fake.queue("discard", PENDING);
    const closing = t.manager.closeWithoutApply();
    await t.clock.advanceTo(t0 + 4_000);
    t.fake
      .called("discard")[0]!
      .answer(ok({ rowGeneration: 2, burnAtMs: t0 + 10_000, undoWindowMs: 10_000 }));
    await closing;
    expect(t.manager.undoBanner).toMatchObject({ expiresAtMs: t0 + 10_000 });
    await t.clock.advanceTo(t0 + 10_000 - 1);
    expect(t.manager.undoBanner).toBeDefined();
    await t.clock.advanceTo(t0 + 10_000);
    expect(t.manager.undoBanner).toBeUndefined();

    // Past the burn: no undo at all.
    t.fake.queue("preview", ok(draft(t.clock.now(), { draftId: "draft-2" })));
    await t.manager.previewDraft({ workspaceId: "ws-1", draftId: "draft-2" });
    const t1 = t.clock.now();
    t.fake.queue("discard", PENDING);
    const late = t.manager.closeWithoutApply();
    await t.clock.advanceTo(t1 + 10_500);
    t.fake
      .called("discard")
      .at(-1)!
      .answer(ok({ rowGeneration: 3, burnAtMs: t1 + 10_000, undoWindowMs: 10_000 }));
    await late;
    expect(t.manager.undoBanner).toBeUndefined();
  });
});

function makeImageBytes(mime: ProactiveImageMime, size: number): Buffer {
  const buf = Buffer.alloc(size, 0x42);
  if (mime === "image/png") {
    Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]).copy(buf, 0);
  } else if (mime === "image/jpeg") {
    Buffer.from([0xff, 0xd8, 0xff, 0xe0]).copy(buf, 0);
  } else {
    buf.write("RIFF", 0, "ascii");
    buf.writeUInt32LE(Math.max(0, size - 8), 4);
    buf.write("WEBP", 8, "ascii");
  }
  return buf;
}

function makeImageWire(
  now: number,
  mime: ProactiveImageMime,
  bytes: Buffer,
  overrides: Record<string, unknown> = {}
) {
  return {
    draft_id: "draft-img",
    draft_rev: 2,
    row_generation: 1,
    root_key: "rk1:0123456789abcdef0123456789abcdef",
    mail_key: "mail-img",
    intent_epoch: "ie-img",
    title: "Architecture diagram",
    artifact_kind: "image",
    artifact_mime: mime,
    body_markdown: "System diagram caption",
    image_base64: bytes.toString("base64"),
    evidence_rev: "ev-img",
    valid_until_ms: now + 60_000,
    expires_at_ms: now + 3_600_000,
    snapshot_at_ms: now,
    stale_unverified: false,
    discussion_updated: false,
    contributing_sources: [],
    ...overrides,
  };
}

function realProxySetup({
  handler,
  clientCapabilities,
  chooseSavePath,
}: {
  handler: (url: URL, init: RequestInit) => Response | Promise<Response>;
  clientCapabilities?: string | readonly string[];
  chooseSavePath?: (suggested: string) => Promise<string | null>;
}) {
  const clock = new ManualMainClock();
  const fence = new AuthEpochFence();
  const seen: { url: URL; method: string; headers: Headers }[] = [];
  const leaseController = new AbortController();
  const lease = {
    authorityInstanceId: "auth-1",
    audience: "https://api.comma.test",
    sessionId: "sess-1",
    generation: 1,
    token: "tok-1",
    signal: leaseController.signal,
  };
  const authority: CommaApiCredentialAuthority = {
    acquireProductCredential: () => lease,
    admissionFailure: () => ({
      code: "session_product_lease_unavailable",
      recovery: { authorityInstanceId: "auth-1", generation: 1, revision: 1 },
    }),
    isCurrentProductCredential: (current) => current === lease,
  };
  const api = createProactiveApi({
    lease: () => lease,
    ...(clientCapabilities !== undefined ? { clientCapabilities } : {}),
    send: (request, url) =>
      proxyCommaApiRequest(
        request,
        url,
        authority,
        async (target, init) => {
          const parsed = new URL(target);
          seen.push({
            url: parsed,
            method: init.method ?? "GET",
            headers: new Headers(init.headers),
          });
          return handler(parsed, init);
        },
        undefined,
        clock
      ),
  });
  const states: ProactiveDraftPreviewState[] = [];
  const windows: ("open" | "close")[] = [];
  const manager = new EphemeralPreviewManager({
    clock,
    api,
    fence,
    isCurrentWorkspace: (id) => id === "ws-1",
    publish: (s) => states.push(s),
    chooseSavePath: chooseSavePath ?? (async () => null),
    openExternal: async () => undefined,
    tempSuffix: () => "t1",
    openWindow: () => windows.push("open"),
    closeWindow: () => windows.push("close"),
  });
  return { clock, fence, api, manager, seen, states, windows };
}

describe("Stage 4A-2: image preview protocol, capabilities, lease_only=1 renewal & atomic save", () => {
  it.each([
    ["image/png", ".png"] as const,
    ["image/jpeg", ".jpg"] as const,
    ["image/webp", ".webp"] as const,
  ])(
    "parses near-2 MiB valid %s through real proxy, saves exact bytes with locked %s extension, and rejects >2 MiB or bad magic",
    async (mime, expectedExt) => {
      const near2MiB = makeImageBytes(mime, PROACTIVE_IMAGE_MAX_BYTES - 128);
      const dir = await folder();
      const suggestedNames: string[] = [];
      let nextBody: unknown;
      const t = realProxySetup({
        clientCapabilities: "device-plugins,blender-plugin",
        chooseSavePath: async (suggested) => {
          suggestedNames.push(suggested);
          return join(dir, suggested);
        },
        handler: (url) => {
          if (url.pathname.endsWith("/apply"))
            return Response.json({ ok: true }, { status: 200 });
          if (url.searchParams.get("lease_only") === "1")
            return Response.json({
              lease_only: true,
              draft_id: "draft-img",
              draft_rev: 2,
              row_generation: 1,
              valid_until_ms: t.clock.now() + 60_000,
              expires_at_ms: t.clock.now() + 3_600_000,
              stale_unverified: false,
              discussion_updated: false,
            });
          return Response.json(nextBody, { status: 200 });
        },
      });

      nextBody = makeImageWire(t.clock.now(), mime, near2MiB);
      const opened = await t.manager.previewDraft({
        workspaceId: "ws-1",
        draftId: "draft-img",
        draftRev: 2,
      });
      expect(opened.ok).toBe(true);
      expect(opened.preview?.artifactKind).toBe("image");
      expect(proactiveDraftPreviewSchema.safeParse(opened.preview).success).toBe(true);
      // Known draftRev is forwarded as expected_draft_rev on first open.
      expect(t.seen[0]!.url.searchParams.get("expected_draft_rev")).toBe("2");
      expect(t.seen[0]!.url.searchParams.get("lease_only")).toBeNull();

      // Atomic save writes exact decoded image bytes with MIME-locked extension.
      const saved = await t.manager.saveDraftLocal({
        workspaceId: "ws-1",
        draftId: "draft-img",
        draftRev: 2,
        suggestedFileName: "diagram.md",
        burnAfterSave: true,
      });
      expect(suggestedNames).toEqual([`diagram${expectedExt}`]);
      expect(saved).toEqual({
        ok: true,
        savedPath: join(dir, `diagram${expectedExt}`),
      });
      const savedBytes = await readFile(saved.savedPath!);
      expect(savedBytes.length).toBe(near2MiB.length);
      expect(savedBytes.equals(near2MiB)).toBe(true);
      expect(await readdir(dir)).toEqual([`diagram${expectedExt}`]);
      expect(t.seen.at(-1)!.url.pathname).toContain("/apply");

      // Over 2 MiB is rejected.
      const over2MiB = makeImageBytes(mime, PROACTIVE_IMAGE_MAX_BYTES + 1);
      nextBody = makeImageWire(t.clock.now(), mime, over2MiB);
      const tooBig = await t.manager.previewDraft({
        workspaceId: "ws-1",
        draftId: "draft-img",
      });
      expect(tooBig).toEqual({ ok: false, errorCode: "bad_answer", retryable: false });
      expect(t.manager.shown).toBeUndefined();

      // Mismatched magic bytes are rejected.
      const wrongMime: ProactiveImageMime =
        mime === "image/png" ? "image/jpeg" : "image/png";
      nextBody = makeImageWire(t.clock.now(), mime, makeImageBytes(wrongMime, 64));
      const badMagic = await t.manager.previewDraft({
        workspaceId: "ws-1",
        draftId: "draft-img",
      });
      expect(badMagic).toEqual({
        ok: false,
        errorCode: "bad_answer",
        retryable: false,
      });
      expect(t.manager.shown).toBeUndefined();
    }
  );

  it("keeps 256 KiB cap on non-preview endpoints and merges x-comma-client-capabilities through real proxy", async () => {
    const t = realProxySetup({
      clientCapabilities: "device-plugins,blender-plugin",
      handler: (url) => {
        if (url.pathname.endsWith("/drafts")) {
          // 300 KiB payload on list_drafts must still be rejected by 256 KiB cap.
          return Response.json({ drafts: [], pad: "x".repeat(300_000) });
        }
        if (
          url.pathname.endsWith("/anchor-trigger") ||
          url.pathname.endsWith("/claim")
        ) {
          return Response.json({ ok: true, skipped_reason: null, proposal: null });
        }
        if (url.pathname.endsWith("/apply")) {
          return Response.json({
            ok: true,
            task_id: "t-1",
            conversation_id: "c-1",
          });
        }
        return Response.json({
          lease_only: true,
          draft_id: "d-1",
          draft_rev: 1,
          row_generation: 1,
          valid_until_ms: t.clock.now() + 60_000,
          expires_at_ms: t.clock.now() + 3_600_000,
          stale_unverified: false,
          discussion_updated: false,
        });
      },
    });
    const sig = new AbortController().signal;
    const listRes = await t.api.listActiveDrafts("ws-1", sig);
    expect(listRes).toMatchObject({ ok: false, errorCode: "bad_answer" });
    await t.api.anchorTrigger(
      {
        workspace_id: "ws-1",
        device_id: "dev-1",
        anchor_type: "slack",
        anchor_key: "slack:acme/C1/1.0",
        breakpoint_kind: "idle_pause",
        auth_epoch: 1,
        client_ts: t.clock.now(),
      },
      sig
    );
    await t.api.claim(
      {
        workspace_id: "ws-1",
        device_id: "dev-1",
        anchor_type: "slack",
        anchor_key: "slack:acme/C1/1.0",
        auth_epoch: 1,
        client_ts: t.clock.now(),
      },
      sig
    );
    await t.api.previewLease("ws-1", "d-1", 1, sig);
    await t.api.applyTask(
      {
        workspaceId: "ws-1",
        mailKey: "m-1",
        lane: "R",
        draftId: "d-1",
        draftRev: 1,
        intentEpoch: "ie-1",
        target: { kind: "sandbox" },
      },
      sig
    );
    expect(t.seen).toHaveLength(5);
    for (const req of t.seen) {
      expect(req.headers.get("x-comma-client-capabilities")).toBe(
        "device-plugins,blender-plugin,proactive-image,proactive-demo"
      );
    }
  });

  it("renews via lease_only=1 without resending image bytes, handles stale_unverified vs row_generation bump, and reopens cleanly", async () => {
    const png = makeImageBytes("image/png", 128);
    let generation = 1;
    let leaseResponse: Record<string, unknown> | null = null;
    const t = realProxySetup({
      handler: (url) => {
        if (url.searchParams.get("lease_only") === "1") {
          return Response.json(leaseResponse);
        }
        return Response.json(
          makeImageWire(t.clock.now(), "image/png", png, {
            row_generation: generation,
          })
        );
      },
    });

    const first = await t.manager.previewDraft({
      workspaceId: "ws-1",
      draftId: "draft-img",
      draftRev: 2,
    });
    expect(first.ok).toBe(true);
    const firstValidUntil = first.preview!.validUntilMs;

    // Renewal 1: same (draft_id, draft_rev, row_generation), stale_unverified=true keeps bytes and marks stale.
    const renewAt1 = firstValidUntil - LEASE_RENEW_AHEAD_MS;
    leaseResponse = {
      lease_only: true,
      draft_id: "draft-img",
      draft_rev: 2,
      row_generation: 1,
      valid_until_ms: renewAt1 + 60_000,
      expires_at_ms: t.clock.now() + 3_600_000,
      stale_unverified: true,
      discussion_updated: false,
    };
    await t.clock.advanceTo(renewAt1);
    expect(t.seen).toHaveLength(2);
    expect(t.seen[1]!.url.searchParams.get("lease_only")).toBe("1");
    expect(t.seen[1]!.url.searchParams.get("expected_draft_rev")).toBe("2");
    expect(t.manager.shown?.artifactKind).toBe("image");
    if (t.manager.shown?.artifactKind === "image") {
      expect(t.manager.shown.imageBase64).toBe(png.toString("base64"));
    }
    expect(t.manager.shown?.staleUnverified).toBe(true);

    // Renewal 2: another device discarded + undid -> same draft_rev=2, row_generation bumped to 2.
    const renewAt2 = renewAt1 + 60_000 - LEASE_RENEW_AHEAD_MS;
    generation = 2;
    leaseResponse = {
      lease_only: true,
      draft_id: "draft-img",
      draft_rev: 2,
      row_generation: 2,
      valid_until_ms: renewAt2 + 60_000,
      expires_at_ms: t.clock.now() + 3_600_000,
      stale_unverified: false,
      discussion_updated: false,
    };
    await t.clock.advanceTo(renewAt2);
    expect(t.manager.shown).toBeUndefined();
    expect(t.manager.state()).toMatchObject({
      status: "error",
      errorCode: "draft_rev_changed",
      retryable: false,
    });
    expect(JSON.stringify(t.manager.state())).not.toContain(png.toString("base64"));
    expect(t.windows).toEqual(["open", "close"]);

    // Old lease timer is stopped; reopening loads the new generation cleanly.
    await t.clock.advanceTo(renewAt2 + 120_000);
    expect(t.seen).toHaveLength(3);
    const reopened = await t.manager.previewDraft({
      workspaceId: "ws-1",
      draftId: "draft-img",
      draftRev: 2,
    });
    expect(reopened.ok).toBe(true);
    expect(reopened.preview?.rowGeneration).toBe(2);
  });

  it("revocation or discard while image save dialog is open writes 0 bytes and sends no save_local_ack", async () => {
    const png = makeImageBytes("image/png", 96);
    const dir = await folder();
    let resolveDialog: ((p: string | null) => void) | undefined;
    const t = realProxySetup({
      chooseSavePath: () => new Promise((resolve) => (resolveDialog = resolve)),
      handler: (url) => {
        if (url.searchParams.get("lease_only") === "1") {
          return Response.json({ error: "permission_unverifiable" }, { status: 503 });
        }
        return Response.json(makeImageWire(t.clock.now(), "image/png", png));
      },
    });
    await t.manager.previewDraft({
      workspaceId: "ws-1",
      draftId: "draft-img",
      draftRev: 2,
    });
    const saving = t.manager.saveDraftLocal({
      workspaceId: "ws-1",
      draftId: "draft-img",
      draftRev: 2,
      suggestedFileName: "chart",
      burnAfterSave: true,
    });
    // Renewal returns 503 permission_unverifiable while save dialog is open.
    await t.clock.advanceTo(t.clock.now() + 60_000 - LEASE_RENEW_AHEAD_MS);
    expect(t.manager.shown).toBeUndefined();
    resolveDialog!(join(dir, "chart.png"));
    expect(await saving).toEqual({ ok: false, errorCode: "lease_expired" });
    expect(await readdir(dir)).toEqual([]);
    expect(t.seen.some((req) => req.url.pathname.endsWith("/apply"))).toBe(false);
  });

  it("rejects lease_only payload on full preview and missing image_base64", async () => {
    let payload: unknown;
    const t = realProxySetup({
      handler: () => Response.json(payload),
    });
    payload = {
      lease_only: true,
      draft_id: "draft-img",
      draft_rev: 2,
      row_generation: 1,
      valid_until_ms: t.clock.now() + 60_000,
      expires_at_ms: t.clock.now() + 3_600_000,
      stale_unverified: false,
      discussion_updated: false,
    };
    const r1 = await t.manager.previewDraft({
      workspaceId: "ws-1",
      draftId: "draft-img",
    });
    expect(r1).toEqual({ ok: false, errorCode: "bad_answer", retryable: false });
    expect(t.manager.shown).toBeUndefined();

    // Missing image_base64 on image draft never enters open preview state.
    payload = makeImageWire(
      t.clock.now(),
      "image/png",
      makeImageBytes("image/png", 32),
      {
        image_base64: "",
      }
    );
    const r2 = await t.manager.previewDraft({
      workspaceId: "ws-1",
      draftId: "draft-img",
    });
    expect(r2).toEqual({ ok: false, errorCode: "bad_answer", retryable: false });
    expect(t.manager.shown).toBeUndefined();

    // Malformed lease_only response (lease_only: false) is rejected by previewLeaseWireSchema.
    payload = {
      lease_only: false,
      draft_id: "draft-img",
      draft_rev: 2,
      row_generation: 1,
      valid_until_ms: t.clock.now() + 60_000,
      expires_at_ms: t.clock.now() + 3_600_000,
      stale_unverified: false,
      discussion_updated: false,
    };
    const r3 = await t.api.previewLease(
      "ws-1",
      "draft-img",
      2,
      new AbortController().signal
    );
    expect(r3).toMatchObject({ ok: false, errorCode: "bad_answer" });
  });
});

describe("Astra R1 blockers & contract tightening", () => {
  it("Blocker 1: verifies live permission after save dialog returns even before lease renewal timer fires (0 write, 0 ACK)", async () => {
    const png = makeImageBytes("image/png", 96);
    const dir = await folder();
    let revoked = false;
    const t = realProxySetup({
      chooseSavePath: async (suggested) => {
        // Server revokes the draft while the save dialog is up (clock does NOT advance to 55s).
        revoked = true;
        return join(dir, suggested);
      },
      handler: (url) => {
        if (url.searchParams.get("lease_only") === "1") {
          return revoked
            ? Response.json({ error: "consent_revoked" }, { status: 403 })
            : Response.json({
                lease_only: true,
                draft_id: "draft-img",
                draft_rev: 2,
                row_generation: 1,
                valid_until_ms: t.clock.now() + 60_000,
                expires_at_ms: t.clock.now() + 3_600_000,
                stale_unverified: false,
                discussion_updated: false,
              });
        }
        return Response.json(makeImageWire(t.clock.now(), "image/png", png));
      },
    });
    await t.manager.previewDraft({
      workspaceId: "ws-1",
      draftId: "draft-img",
      draftRev: 2,
    });
    const saved = await t.manager.saveDraftLocal({
      workspaceId: "ws-1",
      draftId: "draft-img",
      draftRev: 2,
      suggestedFileName: "diagram",
      burnAfterSave: true,
    });
    expect(saved).toEqual({ ok: false, errorCode: "consent_revoked" });
    expect(await readdir(dir)).toEqual([]);
    expect(t.seen.some((req) => req.url.pathname.endsWith("/apply"))).toBe(false);
    expect(t.manager.shown).toBeUndefined();
  });

  it("Blocker 2: refuses extensionless or mismatched save path without overwriting sibling .png, and accepts .jpeg for image/jpeg", async () => {
    const png = makeImageBytes("image/png", 96);
    const dir = await folder();
    const sibling = join(dir, "existing.png");
    await writeFile(sibling, "precious user file");
    const t = realProxySetup({
      chooseSavePath: async () => join(dir, "existing"),
      handler: (url) => {
        if (url.searchParams.get("lease_only") === "1") {
          return Response.json({
            lease_only: true,
            draft_id: "draft-img",
            draft_rev: 2,
            row_generation: 1,
            valid_until_ms: t.clock.now() + 60_000,
            expires_at_ms: t.clock.now() + 3_600_000,
            stale_unverified: false,
            discussion_updated: false,
          });
        }
        return Response.json(makeImageWire(t.clock.now(), "image/png", png));
      },
    });
    await t.manager.previewDraft({
      workspaceId: "ws-1",
      draftId: "draft-img",
      draftRev: 2,
    });
    const saved = await t.manager.saveDraftLocal({
      workspaceId: "ws-1",
      draftId: "draft-img",
      draftRev: 2,
      suggestedFileName: "existing",
      burnAfterSave: true,
    });
    expect(saved).toEqual({ ok: false, errorCode: "invalid_extension" });
    expect(await readFile(sibling, "utf8")).toBe("precious user file");
    expect(await readdir(dir)).toEqual(["existing.png"]);
    expect(t.seen.some((req) => req.url.pathname.endsWith("/apply"))).toBe(false);

    // .jpeg is allowed for image/jpeg.
    const jpeg = makeImageBytes("image/jpeg", 96);
    const dir2 = await folder();
    const t2 = realProxySetup({
      chooseSavePath: async () => join(dir2, "photo.jpeg"),
      handler: (url) => {
        if (url.pathname.endsWith("/apply")) return Response.json({ ok: true });
        if (url.searchParams.get("lease_only") === "1") {
          return Response.json({
            lease_only: true,
            draft_id: "draft-img",
            draft_rev: 2,
            row_generation: 1,
            valid_until_ms: t2.clock.now() + 60_000,
            expires_at_ms: t2.clock.now() + 3_600_000,
            stale_unverified: false,
            discussion_updated: false,
          });
        }
        return Response.json(makeImageWire(t2.clock.now(), "image/jpeg", jpeg));
      },
    });
    await t2.manager.previewDraft({
      workspaceId: "ws-1",
      draftId: "draft-img",
      draftRev: 2,
    });
    const savedJpeg = await t2.manager.saveDraftLocal({
      workspaceId: "ws-1",
      draftId: "draft-img",
      draftRev: 2,
      suggestedFileName: "photo",
      burnAfterSave: true,
    });
    expect(savedJpeg).toEqual({ ok: true, savedPath: join(dir2, "photo.jpeg") });
    const savedJpegBytes = await readFile(join(dir2, "photo.jpeg"));
    expect(savedJpegBytes.length).toBe(jpeg.length);
    expect(savedJpegBytes.equals(jpeg)).toBe(true);
  });

  it("Blocker 3: first open rejects mismatched draftId or draftRev and publishes no body", async () => {
    const png = makeImageBytes("image/png", 64);
    let override: Record<string, unknown> = { draft_id: "draft-other" };
    const t = realProxySetup({
      handler: () =>
        Response.json(makeImageWire(t.clock.now(), "image/png", png, override)),
    });
    const wrongId = await t.manager.previewDraft({
      workspaceId: "ws-1",
      draftId: "draft-img",
      draftRev: 2,
    });
    expect(wrongId).toEqual({
      ok: false,
      errorCode: "draft_rev_changed",
      retryable: false,
    });
    expect(t.manager.shown).toBeUndefined();
    expect(t.manager.state().preview).toBeUndefined();

    override = { draft_rev: 3 };
    const wrongRev = await t.manager.previewDraft({
      workspaceId: "ws-1",
      draftId: "draft-img",
      draftRev: 2,
    });
    expect(wrongRev).toEqual({
      ok: false,
      errorCode: "draft_rev_changed",
      retryable: false,
    });
    expect(t.manager.shown).toBeUndefined();
    expect(t.manager.state().preview).toBeUndefined();
  });

  it("Blocker 4: rejects omitted or prd artifact_kind carrying image fields", async () => {
    const png = makeImageBytes("image/png", 64);
    let payload: Record<string, unknown> = {};
    const t = realProxySetup({ handler: () => Response.json(payload) });

    // Omitted artifact_kind with image_base64.
    const omitted = makeImageWire(t.clock.now(), "image/png", png);
    delete (omitted as Record<string, unknown>).artifact_kind;
    payload = omitted;
    expect(
      await t.manager.previewDraft({ workspaceId: "ws-1", draftId: "draft-img" })
    ).toEqual({ ok: false, errorCode: "bad_answer", retryable: false });

    // Explicit artifact_kind: "prd" with artifact_mime.
    payload = makeImageWire(t.clock.now(), "image/png", png, {
      artifact_kind: "prd",
      image_base64: undefined,
    });
    expect(
      await t.manager.previewDraft({ workspaceId: "ws-1", draftId: "draft-img" })
    ).toEqual({ ok: false, errorCode: "bad_answer", retryable: false });
  });

  it("Contract A: PRD renewal uses full preview without lease_only=1 for backward compatibility", async () => {
    const t = realProxySetup({
      handler: () =>
        Response.json({
          draft_id: "draft-prd",
          draft_rev: 1,
          row_generation: 1,
          root_key: "rk1:0123456789abcdef0123456789abcdef",
          mail_key: "mail-1",
          intent_epoch: "ie-1",
          title: "Legacy PRD",
          body_markdown: "# PRD body",
          evidence_rev: "ev-1",
          valid_until_ms: t.clock.now() + 60_000,
          expires_at_ms: t.clock.now() + 3_600_000,
          snapshot_at_ms: t.clock.now(),
          stale_unverified: false,
          discussion_updated: false,
          contributing_sources: [],
        }),
    });
    const opened = await t.manager.previewDraft({
      workspaceId: "ws-1",
      draftId: "draft-prd",
      draftRev: 1,
    });
    expect(opened.ok).toBe(true);
    await t.clock.advanceTo(opened.preview!.validUntilMs - LEASE_RENEW_AHEAD_MS);
    expect(t.seen).toHaveLength(2);
    expect(t.seen[1]!.url.searchParams.get("expected_draft_rev")).toBe("1");
    expect(t.seen[1]!.url.searchParams.get("lease_only")).toBeNull();
    expect(t.manager.shown?.artifactKind).toBe("prd");
  });
});

describe("Astra R2 blockers", () => {
  it("Blocker 1b: closing while loading A and receiving B/r7 sends 0 discard calls", async () => {
    const png = makeImageBytes("image/png", 64);
    let resolveFetch: ((res: Response) => void) | undefined;
    const t = realProxySetup({
      handler: (url) => {
        if (url.pathname.endsWith("/preview")) {
          return new Promise<Response>((resolve) => (resolveFetch = resolve));
        }
        return Response.json({ ok: true });
      },
    });
    const loading = t.manager.previewDraft({ workspaceId: "ws-1", draftId: "draft-a" });
    await t.manager.closeWithoutApply();
    resolveFetch!(
      Response.json(
        makeImageWire(t.clock.now(), "image/png", png, {
          draft_id: "draft-b",
          draft_rev: 7,
        })
      )
    );
    expect(await loading).toEqual({
      ok: false,
      errorCode: "draft_rev_changed",
      retryable: false,
    });
    expect(t.seen.some((req) => req.url.pathname.includes("/discard"))).toBe(false);
    expect(t.manager.shown).toBeUndefined();
  });

  it("Blocker 2: live re-verify shorter lease (10ms) aborts rename and ACK when write takes 20ms", async () => {
    const png = makeImageBytes("image/png", 96);
    const dir = await folder();
    const clock = new ManualMainClock();
    const fence = new AuthEpochFence();
    const seen: { url: URL }[] = [];
    const leaseController = new AbortController();
    const lease = {
      authorityInstanceId: "auth-1",
      audience: "https://api.comma.test",
      sessionId: "sess-1",
      generation: 1,
      token: "tok-1",
      signal: leaseController.signal,
    };
    const authority: CommaApiCredentialAuthority = {
      acquireProductCredential: () => lease,
      admissionFailure: () => ({
        code: "session_product_lease_unavailable",
        recovery: { authorityInstanceId: "auth-1", generation: 1, revision: 1 },
      }),
      isCurrentProductCredential: (current) => current === lease,
    };
    const api = createProactiveApi({
      lease: () => lease,
      send: (request, url) =>
        proxyCommaApiRequest(
          request,
          url,
          authority,
          async (target) => {
            const parsed = new URL(target);
            seen.push({ url: parsed });
            if (parsed.searchParams.get("lease_only") === "1") {
              return Response.json({
                lease_only: true,
                draft_id: "draft-img",
                draft_rev: 2,
                row_generation: 1,
                valid_until_ms: clock.now() + 10,
                expires_at_ms: clock.now() + 3_600_000,
                stale_unverified: false,
                discussion_updated: false,
              });
            }
            return Response.json(makeImageWire(clock.now(), "image/png", png));
          },
          undefined,
          clock
        ),
    });
    const slowFs: AtomicFs = {
      ...nodeAtomicFs,
      fsync: async (fd) => {
        await clock.advanceTo(clock.now() + 20);
        return nodeAtomicFs.fsync(fd);
      },
    };
    const windows: ("open" | "close")[] = [];
    const manager = new EphemeralPreviewManager({
      clock,
      api,
      fence,
      isCurrentWorkspace: (id) => id === "ws-1",
      publish: () => undefined,
      chooseSavePath: async (suggested) => join(dir, suggested),
      openExternal: async () => undefined,
      openWindow: () => windows.push("open"),
      closeWindow: () => windows.push("close"),
      fs: slowFs,
      tempSuffix: () => "t1",
    });
    await manager.previewDraft({
      workspaceId: "ws-1",
      draftId: "draft-img",
      draftRev: 2,
    });
    const saved = await manager.saveDraftLocal({
      workspaceId: "ws-1",
      draftId: "draft-img",
      draftRev: 2,
      suggestedFileName: "diagram",
      burnAfterSave: true,
    });
    expect(saved).toEqual({ ok: false, errorCode: "lease_expired" });
    expect(await readdir(dir)).toEqual([]);
    expect(seen.some((req) => req.url.pathname.endsWith("/apply"))).toBe(false);
    expect(manager.state().status).not.toBe("open");
    expect(manager.shown).toBeUndefined();
    expect(JSON.stringify(manager.state())).not.toContain(png.toString("base64"));
    expect(windows).toEqual(["open", "close"]);
  });

  it("R3: background lease extension during save dialog (60s -> 115s) succeeds when confirmed at 60.001s", async () => {
    const png = makeImageBytes("image/png", 96);
    const dir = await folder();
    let resolveDialog: ((p: string | null) => void) | undefined;
    const t = realProxySetup({
      chooseSavePath: () => new Promise((resolve) => (resolveDialog = resolve)),
      handler: (url) => {
        if (url.pathname.endsWith("/apply")) return Response.json({ ok: true });
        if (url.searchParams.get("lease_only") === "1") {
          return Response.json({
            lease_only: true,
            draft_id: "draft-img",
            draft_rev: 2,
            row_generation: 1,
            valid_until_ms: t.clock.now() + 60_000,
            expires_at_ms: t.clock.now() + 3_600_000,
            stale_unverified: false,
            discussion_updated: false,
          });
        }
        return Response.json(makeImageWire(t.clock.now(), "image/png", png));
      },
    });
    const t0 = t.clock.now();
    await t.manager.previewDraft({
      workspaceId: "ws-1",
      draftId: "draft-img",
      draftRev: 2,
    });
    const saving = t.manager.saveDraftLocal({
      workspaceId: "ws-1",
      draftId: "draft-img",
      draftRev: 2,
      suggestedFileName: "diagram",
      burnAfterSave: true,
    });
    // Background renewal at 55s extends lease to 115s.
    await t.clock.advanceTo(t0 + 55_000);
    // User confirms save at 60.001s (past original 60s lease, within extended 115s lease).
    await t.clock.advanceTo(t0 + 60_001);
    const target = join(dir, "diagram.png");
    resolveDialog!(target);
    expect(await saving).toEqual({ ok: true, savedPath: target });
    const savedPngBytes = await readFile(target);
    expect(savedPngBytes.length).toBe(png.length);
    expect(savedPngBytes.equals(png)).toBe(true);
    expect(await readdir(dir)).toEqual(["diagram.png"]);
    expect(t.seen.filter((req) => req.url.pathname.endsWith("/apply"))).toHaveLength(1);
  });

  it("R4: first read expiring at arrival or before #armLease never returns preview/imageBase64", async () => {
    const png = makeImageBytes("image/png", 64);

    // 1) Already expired by expiresAtMs (even when validUntilMs is still in the future).
    const t1 = realProxySetup({
      handler: () =>
        Response.json(
          makeImageWire(t1.clock.now(), "image/png", png, {
            valid_until_ms: t1.clock.now() + 60_000,
            expires_at_ms: t1.clock.now(),
          })
        ),
    });
    const expiredRes = await t1.manager.previewDraft({
      workspaceId: "ws-1",
      draftId: "draft-img",
      draftRev: 2,
    });
    expect(expiredRes).toEqual({ ok: false, errorCode: "draft_expired" });
    expect("preview" in expiredRes).toBe(false);
    expect(t1.manager.shown).toBeUndefined();
    expect(t1.manager.state()).toMatchObject({
      status: "error",
      errorCode: "draft_expired",
    });
    expect(JSON.stringify(t1.manager.state())).not.toContain(png.toString("base64"));
    expect(t1.windows).toEqual(["open", "close"]);

    // 2) Valid at open (t0 + 1ms), clock reaches t0 + 1ms by the time #armLease reads clock.now().
    const baseClock = new ManualMainClock();
    const t0 = baseClock.now();
    const fake = new FakeProactiveApi();
    const fence = new AuthEpochFence();
    const windows: ("open" | "close")[] = [];
    const manager = new EphemeralPreviewManager({
      clock: baseClock,
      api: fake.api,
      fence,
      isCurrentWorkspace: (id) => id === "ws-1",
      publish: () => undefined,
      chooseSavePath: async () => null,
      openExternal: async () => undefined,
      openWindow: () => windows.push("open"),
      closeWindow: () => windows.push("close"),
    });
    fake.queue("preview", PENDING);
    const pending = manager.previewDraft({
      workspaceId: "ws-1",
      draftId: "draft-1",
      draftRev: 1,
    });
    await baseClock.advanceTo(t0 + 1);
    fake.called("preview")[0]!.answer(
      ok({
        ...draft(t0),
        artifactKind: "image" as const,
        artifactMime: "image/png" as const,
        imageBase64: png.toString("base64"),
        bodyMarkdown: "caption",
        validUntilMs: t0 + 1,
        expiresAtMs: t0 + 1,
      })
    );
    const raceRes = await pending;
    expect(raceRes).toEqual({ ok: false, errorCode: "draft_expired" });
    expect("preview" in raceRes).toBe(false);
    expect(manager.shown).toBeUndefined();
    expect(manager.state()).toMatchObject({
      status: "error",
      errorCode: "draft_expired",
    });
    expect(JSON.stringify(manager.state())).not.toContain(png.toString("base64"));
    expect(windows).toEqual(["open", "close"]);

    // 3) Still valid -> returns { ok: true, preview } and opens normally.
    const t3 = realProxySetup({
      handler: () => Response.json(makeImageWire(t3.clock.now(), "image/png", png)),
    });
    const okRes = await t3.manager.previewDraft({
      workspaceId: "ws-1",
      draftId: "draft-img",
      draftRev: 2,
    });
    expect(okRes.ok).toBe(true);
    expect(okRes.preview?.artifactKind).toBe("image");
    expect(t3.manager.state().status).toBe("open");
    expect(t3.windows).toEqual(["open"]);
  });
});

function makeDemoWire(
  now: number,
  demoHtml: string,
  overrides: Record<string, unknown> = {}
) {
  return {
    draft_id: "draft-demo",
    draft_rev: 2,
    row_generation: 1,
    root_key: "rk1:0123456789abcdef0123456789abcdef",
    mail_key: "mail-demo",
    intent_epoch: "ie-demo",
    title: "Interactive budget calculator",
    artifact_kind: "demo",
    artifact_mime: "text/html",
    body_markdown: "Offline calculator prototype",
    demo_html: demoHtml,
    evidence_rev: "ev-demo",
    valid_until_ms: now + 60_000,
    expires_at_ms: now + 3_600_000,
    snapshot_at_ms: now,
    stale_unverified: false,
    discussion_updated: false,
    contributing_sources: [],
    ...overrides,
  };
}

describe("Stage 4B-2: demo preview protocol, capability header, lease_only=1 & atomic .html save", () => {
  it("parses 128 KiB valid demo_html, rejects 128 KiB+1, mixed fields, and lease_only with demo_html", async () => {
    const prefix = "<!doctype html><html><body>";
    const suffix = "</body></html>";
    const exact128KiB =
      prefix +
      "a".repeat(PROACTIVE_DEMO_HTML_MAX_BYTES - prefix.length - suffix.length) +
      suffix;
    expect(Buffer.byteLength(exact128KiB, "utf8")).toBe(PROACTIVE_DEMO_HTML_MAX_BYTES);

    let payload: unknown;
    const t = realProxySetup({
      clientCapabilities: "device-plugins",
      handler: () => Response.json(payload),
    });

    // Exact 128 KiB passes + forwards proactive-demo capability.
    payload = makeDemoWire(t.clock.now(), exact128KiB);
    const opened = await t.manager.previewDraft({
      workspaceId: "ws-1",
      draftId: "draft-demo",
      draftRev: 2,
    });
    expect(opened.ok).toBe(true);
    expect(opened.preview?.artifactKind).toBe("demo");
    expect(proactiveDraftPreviewSchema.safeParse(opened.preview).success).toBe(true);
    expect(t.seen[0]!.headers.get("x-comma-client-capabilities")).toBe(
      "device-plugins,proactive-image,proactive-demo"
    );

    // 128 KiB + 1 byte is rejected, and UTF-16 <= 128K but UTF-8 > 128 KiB (50k CJK chars) is rejected by IPC schema.
    payload = makeDemoWire(t.clock.now(), `${exact128KiB}x`);
    expect(
      await t.manager.previewDraft({ workspaceId: "ws-1", draftId: "draft-demo" })
    ).toEqual({ ok: false, errorCode: "bad_answer", retryable: false });
    expect(
      proactiveDraftPreviewSchema.safeParse({
        ...opened.preview,
        demoHtml: "中".repeat(50_000),
      }).success
    ).toBe(false);

    // Mixed fields: prd with demo_html, image with demo_html, demo with image_base64 all rejected.
    payload = makeDemoWire(t.clock.now(), "<p>hi</p>", {
      artifact_kind: "prd",
      artifact_mime: undefined,
    });
    expect(
      await t.manager.previewDraft({ workspaceId: "ws-1", draftId: "draft-demo" })
    ).toEqual({ ok: false, errorCode: "bad_answer", retryable: false });

    payload = makeImageWire(
      t.clock.now(),
      "image/png",
      makeImageBytes("image/png", 64),
      {
        draft_id: "draft-demo",
        demo_html: "<p>bad</p>",
      }
    );
    expect(
      await t.manager.previewDraft({ workspaceId: "ws-1", draftId: "draft-demo" })
    ).toEqual({ ok: false, errorCode: "bad_answer", retryable: false });

    payload = makeDemoWire(t.clock.now(), "<p>hi</p>", {
      image_base64: makeImageBytes("image/png", 64).toString("base64"),
    });
    expect(
      await t.manager.previewDraft({ workspaceId: "ws-1", draftId: "draft-demo" })
    ).toEqual({ ok: false, errorCode: "bad_answer", retryable: false });

    // lease_only=1 carrying demo_html is rejected by previewLeaseWireSchema.
    payload = {
      lease_only: true,
      draft_id: "draft-demo",
      draft_rev: 2,
      row_generation: 1,
      valid_until_ms: t.clock.now() + 60_000,
      expires_at_ms: t.clock.now() + 3_600_000,
      stale_unverified: false,
      discussion_updated: false,
      demo_html: "<p>must not resend</p>",
    };
    expect(
      await t.api.previewLease("ws-1", "draft-demo", 2, new AbortController().signal)
    ).toMatchObject({ ok: false, errorCode: "bad_answer" });
  });

  it("renews demo via lease_only=1, atomically saves exact .html bytes, rejects wrong ext, revocation, and expired first read", async () => {
    const html =
      "<!doctype html><html><body><p>📊</p><button>Calc</button></body></html>";
    const dir = await folder();
    const suggested: string[] = [];
    let nextPath: string | null = null;
    let leaseRevoked = false;
    const t = realProxySetup({
      chooseSavePath: async (name) => {
        suggested.push(name);
        return nextPath ?? join(dir, name);
      },
      handler: (url) => {
        if (url.pathname.endsWith("/apply")) return Response.json({ ok: true });
        if (url.searchParams.get("lease_only") === "1") {
          return leaseRevoked
            ? Response.json({ error: "consent_revoked" }, { status: 403 })
            : Response.json({
                lease_only: true,
                draft_id: "draft-demo",
                draft_rev: 2,
                row_generation: 1,
                valid_until_ms: t.clock.now() + 60_000,
                expires_at_ms: t.clock.now() + 3_600_000,
                stale_unverified: false,
                discussion_updated: false,
              });
        }
        return Response.json(makeDemoWire(t.clock.now(), html));
      },
    });

    const opened = await t.manager.previewDraft({
      workspaceId: "ws-1",
      draftId: "draft-demo",
      draftRev: 2,
    });
    expect(opened.ok).toBe(true);

    // Renewal uses lease_only=1 and preserves in-memory demoHtml.
    await t.clock.advanceTo(opened.preview!.validUntilMs - LEASE_RENEW_AHEAD_MS);
    expect(t.seen[1]!.url.searchParams.get("lease_only")).toBe("1");
    expect(t.manager.shown?.artifactKind).toBe("demo");

    // Wrong extension fails closed with 0 writes and 0 ACK.
    nextPath = join(dir, "calculator.md");
    expect(
      await t.manager.saveDraftLocal({
        workspaceId: "ws-1",
        draftId: "draft-demo",
        draftRev: 2,
        suggestedFileName: "calculator.md",
        burnAfterSave: true,
      })
    ).toEqual({ ok: false, errorCode: "invalid_extension" });
    expect(suggested).toEqual(["calculator.html"]);
    expect(await readdir(dir)).toEqual([]);

    // Valid .html save writes exact UTF-8 bytes and sends 1 ACK.
    nextPath = null;
    const saved = await t.manager.saveDraftLocal({
      workspaceId: "ws-1",
      draftId: "draft-demo",
      draftRev: 2,
      suggestedFileName: "calculator",
      burnAfterSave: true,
    });
    expect(saved).toEqual({ ok: true, savedPath: join(dir, "calculator.html") });
    expect(await readFile(saved.savedPath!, "utf8")).toBe(html);
    expect(await readFile(saved.savedPath!)).toEqual(Buffer.from(html, "utf8"));
    expect(t.seen.filter((r) => r.url.pathname.endsWith("/apply"))).toHaveLength(1);

    // Revocation during save dialog writes 0 bytes and 0 ACK.
    const dir2 = await folder();
    await t.manager.previewDraft({
      workspaceId: "ws-1",
      draftId: "draft-demo",
      draftRev: 2,
    });
    nextPath = join(dir2, "revoked.html");
    leaseRevoked = true;
    expect(
      await t.manager.saveDraftLocal({
        workspaceId: "ws-1",
        draftId: "draft-demo",
        draftRev: 2,
        suggestedFileName: "revoked",
        burnAfterSave: true,
      })
    ).toEqual({ ok: false, errorCode: "consent_revoked" });
    expect(await readdir(dir2)).toEqual([]);
    expect(t.seen.filter((r) => r.url.pathname.endsWith("/apply"))).toHaveLength(1);

    // First read already expired leaks 0 demoHtml.
    const tExp = realProxySetup({
      handler: () =>
        Response.json(
          makeDemoWire(tExp.clock.now(), html, { expires_at_ms: tExp.clock.now() })
        ),
    });
    const expRes = await tExp.manager.previewDraft({
      workspaceId: "ws-1",
      draftId: "draft-demo",
      draftRev: 2,
    });
    expect(expRes).toEqual({ ok: false, errorCode: "draft_expired" });
    expect("preview" in expRes).toBe(false);
    expect(JSON.stringify(tExp.manager.state())).not.toContain(html);
  });

  it("extractMarkdownUrls rejects prefix/substring URL spoofing in openExternalSource", async () => {
    const urls = extractMarkdownUrls(
      "See [Spec](https://acme.example.test/docs/1234) and <https://beta.example.test/p>."
    );
    expect(urls).toContain("https://acme.example.test/docs/1234");
    expect(urls).not.toContain("https://acme.example.test/docs/12");
    expect(urls).toContain("https://beta.example.test/p");

    const t = await preview();
    t.fake.queue(
      "preview",
      ok(
        draft(t.clock.now(), {
          bodyMarkdown: "See [Spec](https://acme.example.test/docs/1234).",
        })
      )
    );
    await t.manager.previewDraft({ workspaceId: "ws-1", draftId: "draft-1" });

    // Substring prefix of the link must be rejected!
    expect(
      await t.manager.openExternalSource({
        url: "https://acme.example.test/docs/12",
      })
    ).toEqual({ ok: false });
    expect(t.opened).toEqual([]);

    // Exact URL is allowed.
    expect(
      await t.manager.openExternalSource({
        url: "https://acme.example.test/docs/1234",
      })
    ).toEqual({ ok: true });
    expect(t.opened).toEqual(["https://acme.example.test/docs/1234"]);
  });

  it("reopening a draft clears pending discard and concurrent discard of active rev closes open preview", async () => {
    const t = await preview();
    t.fake.queue("preview", ok(draft(t.clock.now(), { draftRev: 1 })));
    await t.manager.previewDraft({ workspaceId: "ws-1", draftId: "draft-1" });

    // Discard fails once -> queued in pendingDiscards.
    t.fake.queue("discard", refused(503, "unavailable", true));
    await t.manager.discardDraft({
      workspaceId: "ws-1",
      draftId: "draft-1",
      draftRev: 1,
    });
    expect(t.manager.shown).toBeUndefined();

    // Reopen the same draft immediately -> removes from pendingDiscards so flush does not discard it.
    t.fake.queue("preview", ok(draft(t.clock.now(), { draftRev: 2 })));
    const reopened = await t.manager.previewDraft({
      workspaceId: "ws-1",
      draftId: "draft-1",
      draftRev: 2,
    });
    expect(reopened.ok).toBe(true);
    await t.manager.flushPendingDiscards();
    // Only the initial discard call happened; flush sent 0 extra discards.
    expect(t.fake.called("discard")).toHaveLength(1);
    expect(t.manager.shown?.draftRev).toBe(2);
  });

  it("P1-1: in-flight flushPendingDiscards invalidates reopened same-rev preview (open or loading) without affecting rev+1", async () => {
    // (1) Same-rev reopen completes BEFORE in-flight flush succeeds -> open preview becomes draft_discarded
    {
      const t = await preview();
      t.fake.queue("discard", refused(503, "unavailable", true));
      await t.manager.discardDraft({
        workspaceId: "ws-1",
        draftId: "draft-1",
        draftRev: 1,
      });

      t.fake.queue("discard", PENDING);
      const flushing = t.manager.flushPendingDiscards();
      await Promise.resolve();
      const flushCall = t.fake.called("discard").at(-1)!;

      // Reopen same rev while flush is in flight -> removes from pendingDiscards and opens preview
      t.fake.queue("preview", ok(draft(t.clock.now(), { draftRev: 1 })));
      const reopened = await t.manager.previewDraft({
        workspaceId: "ws-1",
        draftId: "draft-1",
        draftRev: 1,
      });
      expect(reopened.ok).toBe(true);
      expect(t.manager.shown?.draftRev).toBe(1);

      // Flush succeeds -> must STILL invalidate the open same-rev preview!
      flushCall.answer(
        ok({ rowGeneration: 2, burnAtMs: t.clock.now() + 60_000, undoWindowMs: 10_000 })
      );
      await flushing;
      expect(t.manager.shown).toBeUndefined();
      expect(t.states.at(-1)).toMatchObject({
        status: "error",
        errorCode: "draft_discarded",
        retryable: false,
      });
    }

    // (2) In-flight flush succeeds BEFORE same-rev reopen finishes loading -> loading preview invalidated
    {
      const t = await preview();
      t.fake.queue("discard", refused(503, "unavailable", true));
      await t.manager.discardDraft({
        workspaceId: "ws-1",
        draftId: "draft-1",
        draftRev: 1,
      });

      t.fake.queue("discard", PENDING);
      t.fake.queue("preview", PENDING);

      const flushing = t.manager.flushPendingDiscards();
      await Promise.resolve();
      const flushCall = t.fake.called("discard").at(-1)!;
      const reopening = t.manager.previewDraft({
        workspaceId: "ws-1",
        draftId: "draft-1",
        draftRev: 1,
      });
      await Promise.resolve();
      const previewCall = t.fake.called("preview").at(-1)!;

      // Flush succeeds while previewDraft is still loading
      flushCall.answer(
        ok({ rowGeneration: 2, burnAtMs: t.clock.now() + 60_000, undoWindowMs: 10_000 })
      );
      await flushing;
      // Now preview resolves with the discarded rev=1 -> must be rejected as draft_discarded
      previewCall.answer(ok(draft(t.clock.now(), { draftRev: 1 })));
      const res = await reopening;
      expect(res).toMatchObject({ ok: false, errorCode: "draft_discarded" });
      expect(t.manager.shown).toBeUndefined();
    }

    // (3) Reopening newer rev (rev+1) is NOT invalidated by old rev=1 flush success
    {
      const t = await preview();
      t.fake.queue("discard", refused(503, "unavailable", true));
      await t.manager.discardDraft({
        workspaceId: "ws-1",
        draftId: "draft-1",
        draftRev: 1,
      });

      t.fake.queue("discard", PENDING);
      const flushing = t.manager.flushPendingDiscards();
      await Promise.resolve();
      const flushCall = t.fake.called("discard").at(-1)!;

      t.fake.queue("preview", ok(draft(t.clock.now(), { draftRev: 2 })));
      const reopened = await t.manager.previewDraft({
        workspaceId: "ws-1",
        draftId: "draft-1",
        draftRev: 2,
      });
      expect(reopened.ok).toBe(true);

      flushCall.answer(
        ok({ rowGeneration: 2, burnAtMs: t.clock.now() + 60_000, undoWindowMs: 10_000 })
      );
      await flushing;
      expect(t.manager.shown?.draftRev).toBe(2);
    }
  });
});
