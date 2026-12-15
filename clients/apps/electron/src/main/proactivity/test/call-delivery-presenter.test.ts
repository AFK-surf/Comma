import { constants as fsConstants } from "node:fs";
import {
  chmod,
  mkdir,
  mkdtemp,
  open,
  readFile,
  rm,
  stat,
  symlink,
  truncate,
  utimes,
  writeFile,
} from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it, vi } from "vitest";
import type {
  CallFileDelivery,
  ChatAppendedValue,
  VoiceCallValue,
} from "@comma/core/contract";
import {
  CALL_DELIVERY_AUTO_DISMISS_MS,
  CALL_DELIVERY_MAX_BYTES,
  CALL_DELIVERY_MAX_IN_FLIGHT,
  CALL_DELIVERY_TTL_MS,
  CallDeliveryPresenter,
  sanitizeCallDeliveryFileName,
} from "../call-delivery-presenter";
import { proxyCommaApiRequest } from "../../protocol";
import { sessionPresenceExpectationHeader } from "@comma/session-contract";
import type { FileCardHostEvent, FileCardShowInput } from "../file-card-host-bridge";
import { FileCardPresenter, type FileCardHostLike } from "../file-card-presenter";
import { testClock } from "./fakes";

const idleCall: VoiceCallValue = {
  available: true,
  phase: "idle",
  generation: null,
  callId: null,
  textOnly: false,
  workspace: null,
  muted: false,
  connectedAt: null,
  agentName: null,
  routerCall: null,
  callState: null,
  callMode: "voice",
  callDeviceId: null,
  transcripts: [],
  delegations: [],
  lastEnd: null,
};

function makeFakeHost() {
  const shown: FileCardShowInput[] = [];
  const thumbnails: { id: string; png: string }[] = [];
  const quits: number[] = [];
  let spawns = 0;
  let emit: ((e: FileCardHostEvent) => void) | undefined;
  const createCardHost = (
    onEvent: (e: FileCardHostEvent) => void
  ): FileCardHostLike => {
    spawns += 1;
    emit = onEvent;
    return {
      show: (card) => shown.push(card),
      reposition: () => undefined,
      updateMode: () => undefined,
      updateThumbnail: (id, png) => thumbnails.push({ id, png }),
      hide: () => undefined,
      showProposals: () => undefined,
      repositionProposals: () => undefined,
      hideProposals: () => undefined,
      quit: () => quits.push(spawns),
    };
  };
  return {
    createCardHost,
    shown,
    thumbnails,
    quits,
    getSpawns: () => spawns,
    emit: (e: FileCardHostEvent) => emit?.(e),
  };
}

function makeAppended(d: Partial<CallFileDelivery> = {}): ChatAppendedValue {
  return {
    seq: 1,
    target: { workspaceId: "ws_1", groupId: "grp_1", conversationId: "cnv_home" },
    notices: [],
    callFileDeliveries: [
      {
        groupId: "grp_1",
        conversationId: "cnv_home",
        messageId: "msg_1",
        voiceCallId: "vc_1",
        attachmentIndex: 0,
        fileName: "report.pdf",
        mimeType: "application/pdf",
        sizeBytes: 12,
        ...d,
      },
    ],
  };
}

function streamResponse(chunks: Uint8Array[], headers?: Record<string, string>) {
  const body = new ReadableStream<Uint8Array>({
    start(ctrl) {
      for (const c of chunks) ctrl.enqueue(c);
      ctrl.close();
    },
  });
  return new Response(body, headers ? { status: 200, headers } : { status: 200 });
}

async function flush(cd: CallDeliveryPresenter) {
  await cd.whenIdle();
  for (let i = 0; i < 4; i++) await Promise.resolve();
}

const expectedOpenFlags =
  fsConstants.O_CREAT |
  fsConstants.O_EXCL |
  fsConstants.O_WRONLY |
  (fsConstants.O_NOFOLLOW ?? 0);
const memfsOpen: typeof open = (p, flags, mode) => {
  expect(flags).toBe(expectedOpenFlags);
  expect(mode).toBe(0o600);
  return open(p, "wx", mode);
};

describe("CallDeliveryPresenter", () => {
  const dirs: string[] = [];
  afterEach(async () => {
    for (const d of dirs.splice(0)) await rm(d, { recursive: true, force: true });
  });

  it("sanitizes traversal, bidi overrides, control chars, and empty filenames", () => {
    expect(sanitizeCallDeliveryFileName("../../etc/passwd")).toBe("passwd");
    expect(sanitizeCallDeliveryFileName("a\\b\\ev\u202eil.pdf")).toBe("evil.pdf");
    expect(sanitizeCallDeliveryFileName("al\u061cm\u0085.pdf")).toBe("alm.pdf");
    expect(sanitizeCallDeliveryFileName("foo\u0000\u001fbar.txt")).toBe("foobar.txt");
    expect(sanitizeCallDeliveryFileName("   ...   ")).toBe("file");
  });

  it("streams single-attachment Home delivery during call, writes 0600 + quarantine, presents windowCorner copy_or_drag, updates thumbnail, and quits idle host on close", async () => {
    const cacheDir = await mkdtemp(join(tmpdir(), "call-del-"));
    dirs.push(cacheDir);
    const clock = testClock();
    const fake = makeFakeHost();
    const order: string[] = [];
    const origCreate = fake.createCardHost;
    const presenter = new FileCardPresenter({
      createCardHost: (onEvent) => {
        const h = origCreate(onEvent);
        return {
          ...h,
          show: (c) => {
            order.push("show");
            h.show(c);
          },
        };
      },
    });
    const quarantined: string[] = [];
    const copied: string[] = [];
    const homeKept: string[] = [];
    const homeReleased: string[] = [];
    const pngBytes = Buffer.from([0x89, 0x50, 0x4e, 0x47, 1, 2, 3, 4]);
    const cd = new CallDeliveryPresenter({
      clock,
      cacheDir,
      fileCardPresenter: presenter,
      openFile: memfsOpen,
      fetchAttachment: async () =>
        streamResponse([pngBytes], { "content-length": String(pngBytes.length) }),
      copyFile: async (p) => {
        copied.push(p);
        return true;
      },
      createThumbnail: async () => ({
        isEmpty: () => false,
        toPNG: () => Buffer.from("thumb"),
      }),
      applyQuarantine: async (p) => {
        order.push("quarantine");
        quarantined.push(p);
        return true;
      },
      keepHomeAlive: (ws) => {
        homeKept.push(ws);
        return () => homeReleased.push(ws);
      },
    });

    // Idle O(1): zero fetches, zero host spawns.
    cd.onAppended(makeAppended({ messageId: "msg_idle" }));
    await flush(cd);
    expect(fake.getSpawns()).toBe(0);

    cd.onAccountChanged("https://api.example:u_1");
    cd.onVoiceCall({
      ...idleCall,
      phase: "connected",
      callId: "vc_1",
      workspace: "ws_1",
    });
    expect(homeKept).toEqual(["ws_1"]);

    // Screen sharing does not block delivery (only lock screen does).
    cd.onAppended(
      makeAppended({
        messageId: "msg_img",
        fileName: "../\u202eshot.png",
        mimeType: "image/png",
        sizeBytes: pngBytes.length,
      })
    );
    await flush(cd);

    expect(fake.getSpawns()).toBe(1);
    expect(fake.shown).toHaveLength(1);
    const card = fake.shown[0]!;
    expect(card.placement).toBe("windowCorner");
    expect(card.actionMode).toBe("copy_or_drag");
    expect(card.autoDismissMs).toBe(CALL_DELIVERY_AUTO_DISMISS_MS);
    expect(card.fileName).toBe("shot.png");
    expect(card.fileKind).toBe("image");
    expect(quarantined).toEqual([card.filePath]);
    expect(order).toEqual(["quarantine", "show"]);
    expect((await stat(card.filePath)).mode & 0o777).toBe(0o600);
    expect(await readFile(card.filePath)).toEqual(pngBytes);
    expect(fake.thumbnails).toHaveLength(1);

    // Duplicate messageId ignored.
    cd.onAppended(makeAppended({ messageId: "msg_img", fileName: "shot.png" }));
    await flush(cd);
    expect(fake.shown).toHaveLength(1);

    // Hang-up releases Home keep-alive but keeps already-shown card alive.
    cd.onVoiceCall(idleCall);
    expect(homeReleased).toEqual(["ws_1"]);
    expect(presenter.activeOwner).toBe("explicit");

    // Drag completed hides card & quits idle host, and does NOT delete cached file.
    fake.emit({ type: "action", cardId: card.cardId, action: "drag_completed" });
    await flush(cd);
    expect(presenter.activeOwner).toBeUndefined();
    expect(fake.quits).toEqual([1]);
    expect(await readFile(card.filePath)).toEqual(pngBytes);

    // Copy action on a fresh card copies file (never ⌘V), hides card, and quits idle host.
    cd.onVoiceCall({
      ...idleCall,
      phase: "connected",
      callId: "vc_copy",
      workspace: "ws_1",
    });
    cd.onAppended(
      makeAppended({
        messageId: "msg_copy",
        voiceCallId: "vc_copy",
        fileName: "doc.pdf",
      })
    );
    await flush(cd);
    const copyCard = fake.shown[1]!;
    fake.emit({ type: "action", cardId: copyCard.cardId, action: "copy" });
    await flush(cd);
    expect(copied).toEqual([copyCard.filePath]);
    expect(presenter.activeOwner).toBeUndefined();
    expect(fake.quits).toEqual([1, 2]);
    cd.dispose();
  });

  it("releases Home and rejects late deliveries on account switch before idle", async () => {
    const cacheDir = await mkdtemp(join(tmpdir(), "call-del-account-"));
    dirs.push(cacheDir);
    const fake = makeFakeHost();
    const stop = vi.fn();
    const keepHomeAlive = vi.fn(() => stop);
    const fetchAttachment = vi.fn(async () => streamResponse([Buffer.from("old")]));
    const cd = new CallDeliveryPresenter({
      clock: testClock(),
      cacheDir,
      fileCardPresenter: new FileCardPresenter({ createCardHost: fake.createCardHost }),
      keepHomeAlive,
      fetchAttachment,
      openFile: memfsOpen,
      applyQuarantine: async () => true,
    });
    cd.onAccountChanged("acct_1");
    const call: VoiceCallValue = {
      ...idleCall,
      phase: "connected",
      callId: "vc_1",
      workspace: "ws_1",
    };
    cd.onVoiceCall(call);
    cd.onAccountChanged("acct_2");
    cd.onAppended(makeAppended());
    await flush(cd);
    expect(fetchAttachment).not.toHaveBeenCalled();
    expect(fake.shown).toHaveLength(0);
    expect(stop).toHaveBeenCalledTimes(1);

    cd.onVoiceCall({ ...call, callId: "vc_2" });
    expect(keepHomeAlive).toHaveBeenCalledTimes(2);
    cd.dispose();
  });

  it("rejects mismatched callId, >25MiB header, mid-stream >25MiB overflow, and aborts in-flight download on hang-up or lock screen", async () => {
    const cacheDir = await mkdtemp(join(tmpdir(), "call-del-gate-"));
    dirs.push(cacheDir);
    const clock = testClock();
    const fake = makeFakeHost();
    const presenter = new FileCardPresenter({ createCardHost: fake.createCardHost });
    const fetched: string[] = [];
    let aborted = false;
    let mode: "header_big" | "stream_big" | "hang" | "ok" = "header_big";
    const cd = new CallDeliveryPresenter({
      clock,
      cacheDir,
      fileCardPresenter: presenter,
      openFile: memfsOpen,
      applyQuarantine: async () => true,
      copyFile: async () => true,
      fetchAttachment: async (path, signal) => {
        fetched.push(path);
        if (mode === "header_big")
          return streamResponse([new Uint8Array(4)], {
            "content-length": String(CALL_DELIVERY_MAX_BYTES + 1),
          });
        if (mode === "stream_big") {
          const half = new Uint8Array(13 * 1024 * 1024);
          return streamResponse([half, half]);
        }
        if (mode === "hang") {
          return new Promise((_res, rej) => {
            signal.addEventListener("abort", () => {
              aborted = true;
              rej(new Error("aborted"));
            });
          });
        }
        return streamResponse([Buffer.from("hello")]);
      },
    });
    cd.onVoiceCall({
      ...idleCall,
      phase: "connected",
      callId: "vc_1",
      workspace: "ws_1",
    });

    // Mismatched callId & metadata >25MiB rejected before fetch.
    cd.onAppended(makeAppended({ messageId: "m_wrong", voiceCallId: "vc_other" }));
    cd.onAppended(
      makeAppended({ messageId: "m_meta_big", sizeBytes: CALL_DELIVERY_MAX_BYTES + 1 })
    );
    await flush(cd);
    expect(fetched).toHaveLength(0);

    // Content-Length > 25MiB rejected.
    mode = "header_big";
    cd.onAppended(makeAppended({ messageId: "m_hdr_big" }));
    await flush(cd);
    expect(fake.shown).toHaveLength(0);

    // Mid-stream > 25MiB aborted & partial deleted.
    mode = "stream_big";
    cd.onAppended(makeAppended({ messageId: "m_stream_big", sizeBytes: 100 }));
    await flush(cd);
    expect(fake.shown).toHaveLength(0);

    // Hang-up aborts in-flight download.
    mode = "hang";
    cd.onAppended(makeAppended({ messageId: "m_hang" }));
    await Promise.resolve();
    cd.onVoiceCall(idleCall);
    await flush(cd);
    expect(aborted).toBe(true);
    expect(fake.shown).toHaveLength(0);

    // Lock screen vetoes new delivery and hides active card.
    cd.onVoiceCall({
      ...idleCall,
      phase: "connected",
      callId: "vc_2",
      workspace: "ws_1",
    });
    mode = "ok";
    cd.onAppended(makeAppended({ messageId: "m_ok", voiceCallId: "vc_2" }));
    await flush(cd);
    expect(presenter.activeOwner).toBe("explicit");
    cd.onLockScreen(true);
    expect(presenter.activeOwner).toBeUndefined();
    cd.onAppended(makeAppended({ messageId: "m_locked", voiceCallId: "vc_2" }));
    await flush(cd);
    expect(fake.shown).toHaveLength(1);

    // Cleanup removes >24h entries.
    const oldFile = fake.shown[0]!.filePath;
    const oldEntryDir = join(oldFile, "..");
    const past = new Date(clock.now() - CALL_DELIVERY_TTL_MS - 1_000);
    await utimes(oldEntryDir, past, past);
    await cd.cleanupExpired();
    await expect(stat(oldEntryDir)).rejects.toThrow();
    cd.dispose();
  });

  it("handles short writes, fail-closed quarantine, preserveContentLength early abort, concurrency cap, and openFile error body cancel", async () => {
    const cacheDir = await mkdtemp(join(tmpdir(), "call-del-hard-"));
    dirs.push(cacheDir);
    const clock = testClock();
    const fake = makeFakeHost();
    const presenter = new FileCardPresenter({ createCardHost: fake.createCardHost });

    // 1. Short write (writes half-chunk per call) writes full bytes; bytesWritten === 0 deletes partial.
    let zeroWrite = false;
    const shortOpen: typeof open = (async (p, flags, mode) => {
      const fh = await memfsOpen(p, flags, mode);
      const origWrite = fh.write.bind(fh);
      fh.write = (async (buf: Uint8Array, off = 0, len = buf.byteLength) => {
        if (zeroWrite) return { bytesWritten: 0, buffer: buf };
        const step = Math.max(1, Math.floor(len / 2));
        return origWrite(buf, off, step);
      }) as typeof fh.write;
      return fh;
    }) as typeof open;

    let qResult: "ok" | "false" | "reject" = "ok";
    const writtenPaths: string[] = [];
    const cd = new CallDeliveryPresenter({
      clock,
      cacheDir,
      fileCardPresenter: presenter,
      openFile: shortOpen,
      applyQuarantine: async (p) => {
        writtenPaths.push(p);
        if (qResult === "reject") throw new Error("xattr boom");
        return qResult === "ok";
      },
      fetchAttachment: async () => streamResponse([Buffer.from("abcdefghij")]),
    });
    cd.onVoiceCall({
      ...idleCall,
      phase: "connected",
      callId: "vc_h",
      workspace: "ws_1",
    });
    cd.onAppended(makeAppended({ messageId: "m_short", voiceCallId: "vc_h" }));
    await flush(cd);
    expect(fake.shown).toHaveLength(1);
    expect((await readFile(fake.shown[0]!.filePath)).toString()).toBe("abcdefghij");

    // bytesWritten === 0 -> fails & deletes partial file.
    zeroWrite = true;
    cd.onAppended(makeAppended({ messageId: "m_zero", voiceCallId: "vc_h" }));
    await flush(cd);
    expect(fake.shown).toHaveLength(1);
    zeroWrite = false;

    // Quarantine returns false / rejects -> fail-closed: no card shown and file removed.
    qResult = "false";
    cd.onAppended(makeAppended({ messageId: "m_qf", voiceCallId: "vc_h" }));
    await flush(cd);
    expect(fake.shown).toHaveLength(1);
    await expect(stat(writtenPaths[1]!)).rejects.toThrow();

    qResult = "reject";
    cd.onAppended(makeAppended({ messageId: "m_qr", voiceCallId: "vc_h" }));
    await flush(cd);
    expect(fake.shown).toHaveLength(1);
    await expect(stat(writtenPaths[2]!)).rejects.toThrow();
    cd.dispose();

    // 2. Perf-1: real proxyCommaApiRequest(..., { preserveContentLength: true }) rejects >25MiB before reading body.
    let chunksRead = 0;
    const lease = {
      authorityInstanceId: "a1",
      audience: "https://api.example",
      sessionId: "s1",
      generation: 1,
      token: "tok",
      signal: new AbortController().signal,
    };
    const authority = {
      admissionFailure: () => ({ code: "unavailable", message: "no" }),
      acquireProductCredential: () => lease,
      isCurrentProductCredential: () => true,
    };
    const cdProxy = new CallDeliveryPresenter({
      clock,
      cacheDir,
      fileCardPresenter: presenter,
      openFile: memfsOpen,
      applyQuarantine: async () => true,
      fetchAttachment: async (path, signal) => {
        const url = new URL(path, "https://comma.invalid");
        const exp = JSON.stringify({
          authorityInstanceId: lease.authorityInstanceId,
          expectedAudience: lease.audience,
          expectedSessionId: lease.sessionId,
          generation: lease.generation,
        });
        return proxyCommaApiRequest(
          new Request(url, {
            method: "GET",
            signal,
            headers: { [sessionPresenceExpectationHeader]: exp },
          }),
          url,
          authority as never,
          async () =>
            new Response(
              new ReadableStream<Uint8Array>(
                {
                  pull(ctrl) {
                    chunksRead += 1;
                    ctrl.enqueue(new Uint8Array(4));
                    ctrl.close();
                  },
                },
                { highWaterMark: 0 }
              ),
              {
                status: 200,
                headers: { "content-length": String(CALL_DELIVERY_MAX_BYTES + 1) },
              }
            ),
          undefined,
          clock,
          { preserveContentLength: true }
        );
      },
    });
    cdProxy.onVoiceCall({
      ...idleCall,
      phase: "connected",
      callId: "vc_p",
      workspace: "ws_1",
    });
    cdProxy.onAppended(makeAppended({ messageId: "m_proxy_big", voiceCallId: "vc_p" }));
    await flush(cdProxy);
    expect(chunksRead).toBe(0);
    expect(fake.shown).toHaveLength(1);
    cdProxy.dispose();

    // 3. Perf-2: concurrency cap (>4 throttled) + openFile error cancels response body.
    let cancelled = false;
    const cdCap = new CallDeliveryPresenter({
      clock,
      cacheDir,
      fileCardPresenter: presenter,
      openFile: (async () => {
        throw new Error("EACCES");
      }) as typeof open,
      applyQuarantine: async () => true,
      fetchAttachment: async () =>
        new Response(
          new ReadableStream<Uint8Array>({
            cancel() {
              cancelled = true;
            },
            start() {},
          }),
          { status: 200 }
        ),
    });
    cdCap.onVoiceCall({
      ...idleCall,
      phase: "connected",
      callId: "vc_c",
      workspace: "ws_1",
    });
    cdCap.onAppended(makeAppended({ messageId: "m_open_err", voiceCallId: "vc_c" }));
    await flush(cdCap);
    expect(cancelled).toBe(true);
    cdCap.dispose();

    // 4. SCB: concurrency cap <= 4 with bounded queue pumps 5th delivery once a slot frees, and hang-up clears queue.
    let activeNow = 0;
    let peakActive = 0;
    const resolvers: Array<() => void> = [];
    const seenPaths: string[] = [];
    let onFifth!: () => void;
    const fifthStarted = new Promise<void>((r) => (onFifth = r));
    const cdMax = new CallDeliveryPresenter({
      clock,
      cacheDir,
      fileCardPresenter: presenter,
      openFile: memfsOpen,
      applyQuarantine: async () => true,
      fetchAttachment: async (p, signal) => {
        seenPaths.push(p);
        activeNow += 1;
        peakActive = Math.max(peakActive, activeNow);
        if (seenPaths.length === CALL_DELIVERY_MAX_IN_FLIGHT + 1) onFifth();
        await new Promise<void>((res, rej) => {
          signal.addEventListener("abort", () => rej(new Error("aborted")));
          resolvers.push(res);
        }).finally(() => {
          activeNow -= 1;
        });
        return streamResponse([Buffer.from("ok")]);
      },
    });
    cdMax.onVoiceCall({
      ...idleCall,
      phase: "connected",
      callId: "vc_m",
      workspace: "ws_1",
    });
    for (let i = 0; i < CALL_DELIVERY_MAX_IN_FLIGHT + 1; i++)
      cdMax.onAppended(
        makeAppended({
          messageId: `m_cap_${i}`,
          voiceCallId: "vc_m",
          fileName: `f${i}.pdf`,
        })
      );
    expect(peakActive).toBe(CALL_DELIVERY_MAX_IN_FLIGHT);
    expect(seenPaths).toHaveLength(CALL_DELIVERY_MAX_IN_FLIGHT);
    for (let i = 0; i < CALL_DELIVERY_MAX_IN_FLIGHT; i++) resolvers[i]!();
    await fifthStarted;
    resolvers[CALL_DELIVERY_MAX_IN_FLIGHT]!();
    await flush(cdMax);
    expect(seenPaths).toHaveLength(CALL_DELIVERY_MAX_IN_FLIGHT + 1);
    expect(fake.shown.at(-1)?.fileName).toBe("f4.pdf");
    expect(presenter.activeCardId).toBe("call:m_cap_4");

    // Hang-up clears unstarted queue so 5th never starts.
    const beforeHang = seenPaths.length;
    for (let i = 0; i < CALL_DELIVERY_MAX_IN_FLIGHT + 1; i++)
      cdMax.onAppended(
        makeAppended({
          messageId: `m_qh_${i}`,
          voiceCallId: "vc_m",
          fileName: `q${i}.pdf`,
        })
      );
    expect(seenPaths.length - beforeHang).toBe(CALL_DELIVERY_MAX_IN_FLIGHT);
    cdMax.onVoiceCall(idleCall);
    await flush(cdMax);
    expect(seenPaths.length - beforeHang).toBe(CALL_DELIVERY_MAX_IN_FLIGHT);
    cdMax.dispose();
  });

  it("presents local call.file directly without 25MB cap, quarantine, or deletion, and enforces device, $HOME, sensitive-path, and lock gates", async () => {
    const root = await mkdtemp(join(tmpdir(), "call-local-"));
    const home = join(root, "home");
    const sibling = join(root, "home2");
    const outside = join(root, "outside");
    const cacheDir = join(root, "cache");
    dirs.push(root);
    await Promise.all([
      mkdir(join(home, "Desktop"), { recursive: true }),
      mkdir(join(home, ".ssh"), { recursive: true }),
      mkdir(join(home, ".config/gh"), { recursive: true }),
      mkdir(join(home, "Library/Keychains"), { recursive: true }),
      mkdir(sibling, { recursive: true }),
      mkdir(outside, { recursive: true }),
    ]);
    const bigZip = join(home, "Desktop", "Zip archive.zip");
    await writeFile(bigZip, "");
    await truncate(bigZip, 336 * 1024 * 1024);
    const smallPng = join(home, "Desktop", "shot.png");
    await writeFile(smallPng, Buffer.from([0x89, 0x50, 0x4e, 0x47]));
    const bigPng = join(home, "Desktop", "huge.png");
    await writeFile(bigPng, "");
    await truncate(bigPng, CALL_DELIVERY_MAX_BYTES + 1024);
    const sshKey = join(home, ".ssh", "id_rsa");
    await writeFile(sshKey, "secret");
    const ghCfg = join(home, ".config/gh", "hosts.yml");
    await writeFile(ghCfg, "secret");
    const keychain = join(home, "Library/Keychains", "login.keychain-db");
    await writeFile(keychain, "secret");
    const siblingFile = join(sibling, "sneaky.txt");
    await writeFile(siblingFile, "nope");
    const outsideFile = join(outside, "escape.txt");
    await writeFile(outsideFile, "nope");
    const escapeLink = join(home, "Desktop", "escape.link");
    await symlink(outsideFile, escapeLink);
    const unreadable = join(home, "Desktop", "no-read.txt");
    await writeFile(unreadable, "secret");
    await chmod(unreadable, 0o000);

    const fake = makeFakeHost();
    const presenter = new FileCardPresenter({ createCardHost: fake.createCardHost });
    const quarantined: string[] = [];
    const thumbed: string[] = [];
    const cd = new CallDeliveryPresenter({
      clock: testClock(),
      cacheDir,
      fileCardPresenter: presenter,
      fetchAttachment: async () => new Response(null, { status: 500 }),
      deviceId: (ws) => (ws === "ws_1" ? "dev_mac" : undefined),
      homedir: () => home,
      applyQuarantine: async (p) => {
        quarantined.push(p);
        return true;
      },
      createThumbnail: async (p) => {
        thumbed.push(p);
        return { isEmpty: () => false, toPNG: () => Buffer.from("png") };
      },
    });

    // Reject device mismatch, symlink escape, sibling prefix, sensitive dirs, directory, unreadable.
    cd.onVoiceCall({
      ...idleCall,
      phase: "connected",
      callId: "vc_loc",
      workspace: "ws_1",
      files: [
        { id: "f_other_dev", deviceId: "dev_other", path: bigZip },
        { id: "f_escape", deviceId: "dev_mac", path: escapeLink },
        { id: "f_sibling", deviceId: "dev_mac", path: siblingFile },
        { id: "f_ssh", deviceId: "dev_mac", path: sshKey },
        { id: "f_gh", deviceId: "dev_mac", path: ghCfg },
        { id: "f_kc", deviceId: "dev_mac", path: keychain },
        { id: "f_dir", deviceId: "dev_mac", path: join(home, "Desktop") },
        { id: "f_unreadable", deviceId: "dev_mac", path: unreadable },
      ],
    });
    await flush(cd);
    expect(fake.shown).toHaveLength(0);

    // 336 MB ~/Desktop/Zip archive.zip passes directly: no quarantine, no delete, custom label.
    cd.onVoiceCall({
      ...idleCall,
      phase: "connected",
      callId: "vc_loc",
      workspace: "ws_1",
      files: [
        {
          id: "f_zip",
          deviceId: "dev_mac",
          path: "~/Desktop/Zip archive.zip",
          label: "Desktop archive",
        },
      ],
    });
    await flush(cd);
    expect(fake.shown).toHaveLength(1);
    expect(fake.shown[0]).toMatchObject({
      fileName: "Zip archive.zip",
      placement: "windowCorner",
      actionMode: "copy_or_drag",
      reason: "Desktop archive",
      autoDismissMs: CALL_DELIVERY_AUTO_DISMISS_MS,
    });
    expect(quarantined).toHaveLength(0);
    expect((await stat(bigZip)).size).toBe(336 * 1024 * 1024);

    // Duplicate f_zip is ignored; >25MB image skips thumbnail; <=25MB image generates thumbnail.
    cd.onVoiceCall({
      ...idleCall,
      phase: "connected",
      callId: "vc_loc",
      workspace: "ws_1",
      files: [
        { id: "f_zip", deviceId: "dev_mac", path: "~/Desktop/Zip archive.zip" },
        { id: "f_big_png", deviceId: "dev_mac", path: bigPng },
      ],
    });
    await flush(cd);
    expect(fake.shown).toHaveLength(2);
    expect(thumbed).toHaveLength(0);

    cd.onVoiceCall({
      ...idleCall,
      phase: "connected",
      callId: "vc_loc",
      workspace: "ws_1",
      files: [{ id: "f_small_png", deviceId: "dev_mac", path: smallPng }],
    });
    await flush(cd);
    expect(fake.shown).toHaveLength(3);
    expect(thumbed).toHaveLength(1);

    // Lock screen suppresses call.file and does not backfill on unlock.
    cd.onLockScreen(true);
    cd.onVoiceCall({
      ...idleCall,
      phase: "connected",
      callId: "vc_loc",
      workspace: "ws_1",
      files: [{ id: "f_locked", deviceId: "dev_mac", path: smallPng }],
    });
    await flush(cd);
    cd.onLockScreen(false);
    cd.onVoiceCall({
      ...idleCall,
      phase: "connected",
      callId: "vc_loc",
      workspace: "ws_1",
      files: [{ id: "f_locked", deviceId: "dev_mac", path: smallPng }],
    });
    await flush(cd);
    expect(fake.shown).toHaveLength(3);

    // Original file remains untouched on dispose.
    cd.dispose();
    expect((await stat(bigZip)).isFile()).toBe(true);
    await chmod(unreadable, 0o600);
  });

  it("does not stall cloud attachment downloads behind 4 in-flight local call.file checks, and aborts in-flight local checks on hang-up/lock/account switch", async () => {
    const root = await mkdtemp(join(tmpdir(), "call-local-b1-"));
    const home = join(root, "home");
    const cacheDir = join(root, "cache");
    dirs.push(root);
    await mkdir(join(home, "Desktop"), { recursive: true });
    const files: string[] = [];
    for (let i = 0; i < CALL_DELIVERY_MAX_IN_FLIGHT; i++) {
      const p = join(home, "Desktop", `local-${i}.txt`);
      await writeFile(p, `local-${i}`);
      files.push(p);
    }

    const resolvers: (() => void)[] = [];
    const fetched: string[] = [];
    const fake = makeFakeHost();
    const presenter = new FileCardPresenter({ createCardHost: fake.createCardHost });
    const cd = new CallDeliveryPresenter({
      clock: testClock(),
      cacheDir,
      fileCardPresenter: presenter,
      openFile: memfsOpen,
      applyQuarantine: async () => true,
      deviceId: () => "dev_mac",
      homedir: () => home,
      resolveRealPath: (p) =>
        new Promise<string>((resolve) => {
          resolvers.push(() => resolve(p));
        }),
      fetchAttachment: async (path) => {
        fetched.push(path);
        return streamResponse([Buffer.from("cloud-ok")]);
      },
    });
    cd.onAccountChanged("a:u1");

    // 4 local call.file validations stay pending while a cloud attachment arrives.
    cd.onVoiceCall({
      ...idleCall,
      phase: "connected",
      callId: "vc_b1",
      workspace: "ws_1",
      files: files.map((path, i) => ({
        id: `loc_${i}`,
        deviceId: "dev_mac",
        path,
      })),
    });
    cd.onAppended(
      makeAppended({
        messageId: "m_cloud_after_local",
        voiceCallId: "vc_b1",
        fileName: "cloud.pdf",
      })
    );
    while (resolvers.length > 0) resolvers.shift()!();
    await flush(cd);
    expect(fetched).toHaveLength(1);
    expect(fake.shown.some((s) => s.fileName === "cloud.pdf")).toBe(true);

    // In-flight local validation interrupted by hang-up, lock screen, or account change never shows and leaves original file intact.
    const checkAborted = async (id: string, interrupt: () => void) => {
      const before = fake.shown.length;
      cd.onVoiceCall({
        ...idleCall,
        phase: "connected",
        callId: `vc_${id}`,
        workspace: "ws_1",
        files: [{ id, deviceId: "dev_mac", path: files[0]! }],
      });
      interrupt();
      while (resolvers.length > 0) resolvers.shift()!();
      await flush(cd);
      expect(fake.shown).toHaveLength(before);
      expect(await readFile(files[0]!, "utf8")).toBe("local-0");
    };
    await checkAborted("hangup", () => cd.onVoiceCall(idleCall));
    await checkAborted("lock", () => cd.onLockScreen(true));
    cd.onLockScreen(false);
    await checkAborted("acct", () => cd.onAccountChanged("a:u2"));
    cd.dispose();
  });

  it("re-evaluates local call.file on onLocalDeviceChanged, strips BIDI/control chars from display only, and blocks extra sensitive credential paths", async () => {
    const root = await mkdtemp(join(tmpdir(), "call-local-h2-"));
    const home = join(root, "home");
    const cacheDir = join(root, "cache");
    dirs.push(root);
    await Promise.all([
      mkdir(join(home, "Desktop"), { recursive: true }),
      mkdir(join(home, ".docker"), { recursive: true }),
      mkdir(join(home, ".config/gcloud"), { recursive: true }),
    ]);
    const bidiFile = join(home, "Desktop", "invoice\u202egnp.exe");
    const sensFiles = [
      join(home, ".docker", "config.json"),
      join(home, ".git-credentials"),
      join(home, ".config/gcloud", "credentials.db"),
      join(home, ".zsh_history"),
      join(home, ".bash_history"),
      join(home, ".python_history"),
    ];
    await Promise.all([
      writeFile(bidiFile, "bin"),
      ...sensFiles.map((p) => writeFile(p, "secret")),
    ]);

    let readyDev: string | undefined;
    const fake = makeFakeHost();
    const presenter = new FileCardPresenter({ createCardHost: fake.createCardHost });
    const cd = new CallDeliveryPresenter({
      clock: testClock(),
      cacheDir,
      fileCardPresenter: presenter,
      fetchAttachment: async () => new Response(null, { status: 500 }),
      deviceId: (ws) => (ws === "ws_1" ? readyDev : undefined),
      homedir: () => home,
    });

    // Cold-start race: call.file arrives before deviceId is ready.
    cd.onVoiceCall({
      ...idleCall,
      phase: "connected",
      callId: "vc_cold",
      workspace: "ws_1",
      files: [
        ...sensFiles.map((path, i) => ({ id: `sens_${i}`, deviceId: "dev_mac", path })),
        {
          id: "f_bidi",
          deviceId: "dev_mac",
          path: bidiFile,
          label: "\u202e\u0007   ",
        },
      ],
    });
    await flush(cd);
    expect(fake.shown).toHaveLength(0);

    // Device becomes ready -> onLocalDeviceChanged replays current call files once (sensitive blocked, BIDI stripped from display only).
    readyDev = "dev_mac";
    cd.onLocalDeviceChanged();
    await flush(cd);
    expect(fake.shown).toHaveLength(1);
    expect(fake.shown[0]).toMatchObject({
      fileName: "invoicegnp.exe",
      fileExtension: "exe",
      fileKind: "file",
      reason: "Sent during call",
    });
    expect(fake.shown[0]!.filePath).toContain("invoice\u202egnp.exe");

    // Repeated notification does not duplicate already-seen file.
    cd.onLocalDeviceChanged();
    await flush(cd);
    expect(fake.shown).toHaveLength(1);
    cd.dispose();
  });

  it("never backfills locked or pre-lock local call.file when localDeviceId arrives after unlock", async () => {
    const root = await mkdtemp(join(tmpdir(), "call-local-lock-dev-"));
    const home = join(root, "home");
    const cacheDir = join(root, "cache");
    dirs.push(root);
    await mkdir(join(home, "Desktop"), { recursive: true });
    const f1 = join(home, "Desktop", "one.txt");
    const f2 = join(home, "Desktop", "two.txt");
    await Promise.all([writeFile(f1, "1"), writeFile(f2, "2")]);

    let readyDev: string | undefined;
    const fake = makeFakeHost();
    const presenter = new FileCardPresenter({ createCardHost: fake.createCardHost });
    const cd = new CallDeliveryPresenter({
      clock: testClock(),
      cacheDir,
      fileCardPresenter: presenter,
      fetchAttachment: async () => new Response(null, { status: 500 }),
      deviceId: (ws) => (ws === "ws_1" ? readyDev : undefined),
      homedir: () => home,
    });

    // Case 1: locked + localDeviceId not ready -> vf_1 arrives -> unlock -> device ready -> 0 cards; new vf_2 -> 1 card.
    cd.onLockScreen(true);
    cd.onVoiceCall({
      ...idleCall,
      phase: "connected",
      callId: "vc_lk1",
      workspace: "ws_1",
      files: [{ id: "vf_1", deviceId: "dev_mac", path: f1 }],
    });
    await flush(cd);
    cd.onLockScreen(false);
    readyDev = "dev_mac";
    cd.onLocalDeviceChanged();
    cd.onLocalDeviceChanged();
    await flush(cd);
    expect(fake.shown).toHaveLength(0);

    cd.onVoiceCall({
      ...idleCall,
      phase: "connected",
      callId: "vc_lk1",
      workspace: "ws_1",
      files: [
        { id: "vf_1", deviceId: "dev_mac", path: f1 },
        { id: "vf_2", deviceId: "dev_mac", path: f2, label: "a\u061c\u0085b" },
      ],
    });
    await flush(cd);
    expect(fake.shown).toHaveLength(1);
    expect(fake.shown[0]).toMatchObject({ fileName: "two.txt", reason: "ab" });

    // Case 2: unlocked + localDeviceId not ready -> vf_pre arrives -> lock -> unlock -> device ready -> 0 new cards.
    readyDev = undefined;
    cd.onVoiceCall({
      ...idleCall,
      phase: "connected",
      callId: "vc_lk2",
      workspace: "ws_1",
      files: [{ id: "vf_pre", deviceId: "dev_mac", path: f1 }],
    });
    await flush(cd);
    cd.onLockScreen(true);
    cd.onLockScreen(false);
    readyDev = "dev_mac";
    cd.onLocalDeviceChanged();
    await flush(cd);
    expect(fake.shown).toHaveLength(1);
    cd.dispose();
  });
});
