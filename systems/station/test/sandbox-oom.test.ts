import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, test } from "node:test";
import {
  formatHistory,
  formatInbound,
  RESUME_AFTER_RESTART,
  sandboxMemoryInstructions,
} from "../src/agents/instructions.ts";
import { describeExitWithOom } from "../src/agents/process.ts";
import { RuntimeStartError, type OpenOptions, type RuntimeEvent } from "../src/agents/runtime.ts";
import { Jobs } from "../src/jobs/jobs.ts";
import { setStationLang } from "../src/ops/i18n.ts";
import {
  formatMemSize,
  formatMemSummary,
  oomKillDelta,
  parseMemInfo,
  parseOomKillCount,
  setOomReaderForTest,
} from "../src/ops/oom.ts";
import { sessionKey } from "../src/sessions/hub.ts";
import { Store, type MessageRow, type PendingMessage } from "../src/store/store.ts";
import { FakeDriver, Rig, message, settle, testClock } from "./hub-fakes.ts";

class FlakyDriver extends FakeDriver {
  failOpen: string | null = null;
  override async open(options: OpenOptions, events: (event: RuntimeEvent) => void) {
    if (this.failOpen !== null) throw new RuntimeStartError(this.failOpen);
    return super.open(options, events);
  }
}

const dirs: string[] = [];
const stores: Store[] = [];
const jobsList: Jobs[] = [];

after(async () => {
  setOomReaderForTest(null);
  for (const j of jobsList) await j.shutdown().catch(() => undefined);
  for (const s of stores) {
    try {
      s.close();
    } catch {}
  }
  for (const d of dirs) rmSync(d, { recursive: true, force: true });
});

test("parses /proc/vmstat oom_kill and /proc/meminfo MemTotal/SwapTotal", () => {
  assert.equal(parseOomKillCount("nr_free_pages 100\noom_kill 7\npgfault 42\n"), 7);
  assert.equal(parseOomKillCount("nr_free_pages 100\n"), null);
  assert.equal(oomKillDelta(3, 5), 2);
  assert.equal(oomKillDelta(5, 5), 0);
  assert.equal(oomKillDelta(null, 5), 0);

  const mem = parseMemInfo("MemTotal:        4194304 kB\nMemFree:         1000000 kB\nSwapTotal:        524288 kB\n");
  assert.deepEqual(mem, { memTotalMiB: 4096, swapTotalMiB: 512 });
  assert.equal(formatMemSize(4096), "4 GiB");
  assert.equal(formatMemSize(512), "512 MiB");
  assert.equal(formatMemSummary(mem), "RAM 4 GiB, swap 512 MiB");
});

test("describeExitWithOom annotates SIGKILL and 137 only when oom_kill increased", () => {
  const mem = { memTotalMiB: 4096, swapTotalMiB: 0 };
  const sigkill = describeExitWithOom({ code: null, signal: "KILL" }, 1, mem);
  assert.ok(sigkill.includes("SIGKILL"));
  assert.ok(sigkill.includes("likely killed by the sandbox Linux OOM killer"));
  assert.ok(sigkill.includes("RAM 4 GiB, swap 0 MiB"));

  const code137 = describeExitWithOom({ code: 137, signal: null }, 2, mem);
  assert.ok(code137.includes("137"));
  assert.ok(code137.includes("likely killed by the sandbox Linux OOM killer"));

  assert.equal(describeExitWithOom({ code: null, signal: "KILL" }, 0, mem), "SIGKILL");
  assert.equal(describeExitWithOom({ code: 1, signal: null }, 3, mem), "1");
  assert.equal(describeExitWithOom({ code: null, signal: "TERM" }, 3, mem), "SIGTERM");
});

test("sandboxMemoryInstructions renders real MemTotal/SwapTotal and +300 OOM guidance", () => {
  assert.equal(sandboxMemoryInstructions(null), null);
  const text = sandboxMemoryInstructions({ memTotalMiB: 4096, swapTotalMiB: 0 })!;
  assert.ok(text.includes("4 GiB RAM"));
  assert.ok(text.includes("0 MiB swap"));
  assert.ok(text.includes("oom_score_adj=+300"));
  assert.ok(text.includes("often indicates a guest OOM"));
});

test("platform notice authorKind=ember renders as salix bot instead of another agent", () => {
  const msg: MessageRow = {
    thread: 1,
    n: 2,
    ts: "2.000000",
    authorKind: "ember",
    author: "salix",
    text: "[Sandbox Recovery] Previous sandbox run ended (lost: kernel OOM).",
    attachments: [],
    quotes: [],
    declared: null,
    client: null,
    agentIdentity: null,
    createdAt: 0,
    editedAt: null,
  };
  const pending: PendingMessage = {
    connect: "task",
    surface: "task",
    channel: "TASK",
    threadTs: "1.000000",
    message: msg,
  };
  const inbound = formatInbound([pending], new Set(), new Map(), new Map());
  assert.ok(inbound.includes('from="salix" bot'), inbound);
  assert.ok(!inbound.includes("another agent"), inbound);

  const hist = formatHistory([msg], "task", "TASK/1.000000", "self", new Map());
  assert.ok(hist.includes('from="salix" bot'), hist);
  assert.ok(!hist.includes("another agent"), hist);
});

test("background job exit 137 with oom_kill delta reports likely Linux OOM killer; SIGTERM does not", async () => {
  const dir = mkdtempSync(join(tmpdir(), "jobs-oom-test-"));
  dirs.push(dir);
  const work = join(dir, "work");
  mkdirSync(work, { recursive: true });
  const store = Store.open(":memory:");
  stores.push(store);

  let oomCount = 10;
  let resolveOom!: (text: string) => void;
  const oomNotified = new Promise<string>((resolve) => {
    resolveOom = resolve;
  });
  let resolveTerm!: (text: string) => void;
  const termNotified = new Promise<string>((resolve) => {
    resolveTerm = resolve;
  });

  const jobs = new Jobs({
    store,
    data: dir,
    notify: (session, text) => {
      if (session === "s-oom") resolveOom(text);
      if (session === "s-term") resolveTerm(text);
    },
    link: () => null,
    oom: {
      readOomKillCount: () => {
        const current = oomCount;
        oomCount += 1;
        return current;
      },
      readMemInfo: () => ({ memTotalMiB: 4096, swapTotalMiB: 0 }),
    },
  });
  jobsList.push(jobs);

  const oomJob = jobs.start("s-oom", "build", "exit 137", work, null, false);
  const oomMsg = await oomNotified;
  assert.equal(store.getJob(oomJob.id)?.state, "exited");
  assert.ok(oomMsg.includes("likely terminated by the sandbox Linux OOM killer"), oomMsg);
  assert.ok(oomMsg.includes("RAM 4 GiB"), oomMsg);

  // SIGTERM (code 143 or signal SIGTERM) must NOT report OOM even when oom_kill increased.
  const termJob = jobs.start("s-term", "term-test", "kill -TERM $$", work, null, false);
  const termMsg = await termNotified;
  assert.equal(store.getJob(termJob.id)?.state, "exited");
  assert.ok(!termMsg.includes("OOM killer"), termMsg);
});

test("actor turn exited with SIGKILL and oom_kill delta posts OOM notice; exit 1 with OOM stderr text does not", async () => {
  setStationLang("en");
  let oomCount = 4;
  setOomReaderForTest({
    readOomKillCount: () => oomCount,
    readMemInfo: () => ({ memTotalMiB: 4096, swapTotalMiB: 0 }),
  });
  try {
    const r = new Rig({ maxNudges: 0 });
    await r.accept(message());
    await settle();
    oomCount = 5;
    r.claude.last().end({ kind: "failed", reason: "exited", message: "claude exited (SIGKILL) during the turn" });
    await settle();
    const notice = r.chat.lastText();
    assert.ok(notice.includes("likely terminated by the sandbox Linux OOM killer"), notice);
    assert.ok(notice.includes("RAM 4 GiB, swap 0 MiB"), notice);

    // Exit code 1 whose stderr quotes a child "exited (137) - likely killed by the sandbox Linux OOM killer" must NOT be misclassified as parent OOM.
    await r.accept(message());
    await settle();
    r.claude.last().end({
      kind: "failed",
      reason: "exited",
      message: "claude exited (1) during the turn: worker exited (137) - likely killed by the sandbox Linux OOM killer",
    });
    await settle();
    const nonOomNotice = r.chat.lastText();
    assert.ok(nonOomNotice.includes("Agent process exited unexpectedly"), nonOomNotice);
    assert.ok(!nonOomNotice.includes("Agent process was likely terminated by the sandbox Linux OOM killer"), nonOomNotice);
    await r.close();
  } finally {
    setOomReaderForTest(null);
  }
});

test("recover() keeps running=true on cannot_start and resumes via real hub.retryCannotStart() with empty queue", async () => {
  const tc = testClock();
  const first = new Rig({ maxNudges: 0, clock: tc.clock });
  const m = message();
  await first.accept(m);
  await settle();
  const key = sessionKey("cl", "C1", m.threadTs);
  assert.equal(first.store.getSession(key)?.running, true);

  const claude = new FlakyDriver("claude");
  claude.failOpen = "credentials not synced yet";
  const hub = first.newHub({
    chats: (id) => (id === "cl" ? first.chat : undefined),
    drivers: [claude, new FakeDriver("codex")],
    internal: false,
  });

  hub.recover();
  await tc.begun(1);
  assert.equal(first.store.getSession(key)?.running, true, "running stays true across cannot_start retry");
  assert.equal(claude.count(), 0);

  // Credentials arrive: profilesChanged calls hub.retryCannotStart() while pendingMessages is empty.
  claude.failOpen = null;
  hub.retryCannotStart();
  await settle();

  assert.equal(claude.count(), 1, "hub.retryCannotStart() resumed recovery with empty queue");
  assert.ok(claude.last().prompts[0]?.includes(RESUME_AFTER_RESTART), JSON.stringify(claude.last().prompts));
  await hub.shutdown();
  await first.close();
});

test("recover() preserves both RESUME_AFTER_RESTART and a job notice that arrives before credentials are ready", async () => {
  const tc = testClock();
  const first = new Rig({ maxNudges: 0, clock: tc.clock });
  const m = message();
  await first.accept(m);
  await settle();
  const key = sessionKey("cl", "C1", m.threadTs);

  const claude = new FlakyDriver("claude");
  claude.failOpen = "credentials not synced yet";
  const hub = first.newHub({
    chats: (id) => (id === "cl" ? first.chat : undefined),
    drivers: [claude, new FakeDriver("codex")],
    internal: false,
  });

  hub.recover();
  await tc.begun(1);
  assert.equal(claude.count(), 0);

  // Job notice arrives BEFORE credentials are ready: open fails, so notice must stay queued.
  hub.notify(key, 'Job "build" (job_1) ended with exit code 0.');
  await tc.begun(2);
  assert.equal(claude.count(), 0);

  // Credentials become ready and retryCannotStart() fires: runtime receives BOTH recovery banner and job notice.
  claude.failOpen = null;
  hub.retryCannotStart();
  await settle();

  assert.equal(claude.count(), 1);
  const prompt = claude.last().prompts[0] ?? "";
  assert.ok(prompt.includes(RESUME_AFTER_RESTART), prompt);
  assert.ok(prompt.includes('Job "build" (job_1) ended with exit code 0.'), prompt);
  await hub.shutdown();
  await first.close();
});
