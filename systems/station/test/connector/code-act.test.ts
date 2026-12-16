import assert from "node:assert/strict";
import { writeFileSync } from "node:fs";
import { join } from "node:path";
import { test } from "node:test";
import { Effect, Layer } from "effect";
import {
  BROWSER_CODE_ACT_HELP,
  COMPUTER_USE_CODE_ACT_HELP,
  computerUseCodeActHelp,
  extractComputerUseSnapshotId,
  runBrowserCodeAct,
  runComputerUseCodeAct,
} from "../../src/connector/code-act.ts";
import { ClientControl, StationMcp, runCommaClientCli } from "../../src/connector/comma-client-cli.ts";
import { tempDir } from "./support/temp.ts";

const noStation = Layer.succeed(StationMcp)({ call: () => Effect.fail(new Error("no station")) });

test("browser Code-Act collapses a 3-page paginated extraction loop and keeps tab metadata updated", async () => {
  const pages = [
    { items: ["alpha", "beta"], hasNext: true },
    { items: ["gamma", "delta"], hasNext: true },
    { items: ["epsilon"], hasNext: false },
  ];
  let pageIndex = 0;
  const calls: Array<{ module: string; api: string; input: Record<string, unknown> }> = [];

  const control = Layer.succeed(ClientControl)({
    call: (_token, body) =>
      Effect.sync(() => {
        const req = body as { module: string; api: string; input: Record<string, unknown> };
        calls.push(req);
        if (req.api === "open-tab") return { target: { tabId: "tab-1", url: req.input.url, title: "Results 1" } };
        if (req.api === "send-cdp-command") {
          const expr = String((req.input.params as Record<string, unknown>)?.expression ?? "");
          if (expr.includes("readPage")) return { result: { result: { value: pages[pageIndex] } } };
        }
        if (req.api === "click" && req.input.target === "text=Next") {
          pageIndex++;
          return {
            tabId: "tab-1",
            url: `https://example.test/page/${pageIndex + 1}`,
            title: `Results ${pageIndex + 1}`,
          };
        }
        if (req.api === "close-tab") return { closed: { tabId: "tab-1" } };
        return { ok: true };
      }),
  });

  const script = `
    const tab = await browser.open("https://example.test/page/1");
    const all = [];
    for (let i = 0; i < 5; i++) {
      const page = await tab.eval("readPage()");
      all.push(...page.items);
      if (!page.hasNext) break;
      await tab.click("text=Next");
    }
    const finalMeta = { url: tab.url, title: tab.title };
    await tab.close();
    log("collected", all.length);
    return { count: all.length, items: all, finalMeta };
  `;

  const output: string[] = [];
  let exitCode = 0;
  await Effect.runPromise(
    runCommaClientCli(["run", "-"], {
      env: { COMMA_CLIENT_CONTROL_URL: "http://main.test", COMMA_CLIENT_CONTROL_TOKEN: "tok" },
      stdout: (text) => void output.push(text),
      exit: (code) => void (exitCode = code),
      readStdin: async () => script,
    }).pipe(Effect.provide(Layer.merge(control, noStation))),
  );

  assert.equal(exitCode, 0);
  const parsed = JSON.parse(output.join(""));
  assert.equal(parsed.ok, true);
  assert.deepEqual(parsed.result, {
    count: 5,
    items: ["alpha", "beta", "gamma", "delta", "epsilon"],
    finalMeta: { url: "https://example.test/page/3", title: "Results 3" },
  });
  assert.deepEqual(parsed.logs, ["collected 5"]);
  assert.equal(parsed.calls, 7);
  assert.equal(calls.length, 7);
});

test("comma run reads real BrowserAgentSession snapshot field (res.snapshot), preserves duplicate lines in diff, and resolves file path via io.cwd", async () => {
  let snapCount = 0;
  const control = Layer.succeed(ClientControl)({
    call: (_token, body) =>
      Effect.sync(() => {
        const req = body as { api: string; input: Record<string, unknown> };
        if (req.api === "snapshot") {
          snapCount++;
          // Matches real BrowserAgentSession.#observe shape: `{ snapshot, url, title, scope, truncated }` (NO `.text` field).
          return {
            tabId: "t1",
            url: "https://example.test",
            title: "Form",
            scope: "viewport",
            truncated: false,
            snapshot:
              snapCount === 1
                ? "textbox [e1] Name\nbutton [e2] Save\ntext Pending"
                : "textbox [e1] Name (Ada)\nbutton [e2] Save\ntext Pending\ntext Pending\ntext Saved!",
          };
        }
        return { ok: true, received: req.input };
      }),
  });

  const env = { COMMA_CLIENT_CONTROL_URL: "http://main.test", COMMA_CLIENT_CONTROL_TOKEN: "tok" };
  const dir = tempDir();
  const runCli = async (args: string[], cwd?: string) => {
    const out: string[] = [];
    let code = 0;
    await Effect.runPromise(
      runCommaClientCli(args, {
        env,
        cwd,
        stdout: (t) => void out.push(t),
        exit: (c) => void (code = c),
      }).pipe(Effect.provide(Layer.merge(control, noStation))),
    );
    return { code, body: JSON.parse(out.join("")) };
  };

  const inline = await runCli([
    "run",
    "--code",
    `
      const tab = browser.tab("t1");
      const first = await tab.snapshot();
      await tab.fill("e1", "Ada");
      const second = await tab.snapshot({ diff: true });
      return { firstSnap: first.snapshot, changed: second.changed, diff: second.diff };
    `,
  ]);
  assert.equal(inline.code, 0);
  assert.equal(inline.body.ok, true);
  assert.match(inline.body.result.firstSnap, /textbox \[e1\] Name/);
  assert.equal(inline.body.result.changed, true);
  assert.match(inline.body.result.diff, /\+ text Pending/);
  assert.match(inline.body.result.diff, /\+ text Saved!/);
  assert.match(inline.body.result.diff, /- textbox \[e1\] Name/);

  writeFileSync(join(dir, "relative-task.js"), 'return { helpHasSnapshot: help().includes("{ snapshot, url, title") };');
  const fromRelativeFile = await runCli(["run", "relative-task.js"], dir);
  assert.equal(fromRelativeFile.code, 0);
  assert.deepEqual(fromRelativeFile.body.result, { helpHasSnapshot: true });
});

test("browser Code-Act throws on tab.actions failedStep, preserves tab.eval statements/semicolons, and kills script un-catchably on user_took_control", async () => {
  const seenEvalExprs: string[] = [];
  const evalCheck = await runBrowserCodeAct({
    code: `
      const tab = browser.tab("t1");
      await tab.eval("document.title;");
      await tab.eval("const els = [1, 2]; els.length;");
      await tab.eval("document.title // heading");
      await tab.eval("{ a: 1, b: 2 }");
      return true;
    `,
    invoke: async (_mod, api, input) => {
      if (api === "send-cdp-command") {
        const expr = String((input.params as Record<string, unknown>)?.expression ?? "");
        seenEvalExprs.push(expr);
        return { result: { result: { value: "ok" } } };
      }
      return { ok: true };
    },
  });
  assert.equal(evalCheck.ok, true);
  assert.deepEqual(seenEvalExprs, [
    "document.title;",
    "const els = [1, 2]; els.length;",
    "document.title // heading",
    "({ a: 1, b: 2 }\n)",
  ]);

  const failedBatch = await runBrowserCodeAct({
    code: `
      const tab = browser.tab("t1");
      await tab.actions([{ op: "click", ref: "e9" }, { op: "click", ref: "e10" }]);
      return "should-not-reach";
    `,
    invoke: async (_mod, api) => {
      if (api === "actions") {
        return {
          tabId: "t1",
          url: "https://example.test",
          title: "Page",
          stepsCompleted: 0,
          failedStep: { index: 0, op: "click", error: "target_not_found" },
        };
      }
      return { ok: true };
    },
  });
  assert.equal(failedBatch.ok, false);
  assert.match(String(failedBatch.error), /failed at step 1 \(click\) \(target_not_found\)/);

  // Even if user script wraps calls in try/catch, user_took_control terminates the child via SIGKILL immediately.
  const seenApis: string[] = [];
  const takeover = await runBrowserCodeAct({
    code: `
      const tab = browser.tab("t1");
      try {
        await tab.click("e1");
      } catch (e) {
        log("tried to catch");
        await tab.click("e2");
        return "swallowed";
      }
    `,
    invoke: async (_mod, api, input) => {
      seenApis.push(`${api}:${String(input.ref ?? "")}`);
      return {
        tabId: "t1",
        error: "user_took_control",
        message: "The user took control of this browser tab.",
      };
    },
  });
  assert.equal(takeover.ok, false);
  assert.match(String(takeover.error), /user_took_control/);
  assert.deepEqual(seenApis, ["click:e1"]);
});

test("Code-Act isolates process, blocks all VM/prototype escapes, survives post-await infinite loops & OOM, and prevents orphan clicks", async () => {
  // 1. DOM/fetch traps and zero Node globals.
  const domErr = await runBrowserCodeAct({
    code: "return document.title;",
    invoke: async () => ({ ok: true }),
  });
  assert.equal(domErr.ok, false);
  assert.match(String(domErr.error), /'document' is not defined here/);
  assert.match(String(domErr.error), /tab\.eval/);

  const fetchErr = await runBrowserCodeAct({
    code: 'return await fetch("https://example.test");',
    invoke: async () => ({ ok: true }),
  });
  assert.equal(fetchErr.ok, false);
  assert.match(String(fetchErr.error), /'fetch' is not defined here/);

  // 2. Prototype-chain Function constructor escape (host function, VM function, dynamic import) all fail.
  const prevSecret = process.env.COMMA_CODE_ACT_TEST_SECRET;
  process.env.COMMA_CODE_ACT_TEST_SECRET = "top-secret-token";
  try {
    const { outcome: escapeCheck } = await runComputerUseCodeAct({
      code: `
        const results = {};
        for (const [name, fn] of [
          ["cuaCtor", () => cua.listApps.constructor("return process")()],
          ["fnCtor", () => (() => {}).constructor("return process")()],
          ["evalCall", () => eval("1+1")],
          ["funcCtor", () => Function("return 1")()],
        ]) {
          try { fn(); results[name] = "ESCAPED"; } catch (e) { results[name] = e.name; }
        }
        try { await import("node:fs"); results.dynImport = "ESCAPED"; } catch (e) { results.dynImport = "BLOCKED"; }
        return {
          results,
          proc: typeof process,
          req: typeof require,
          helpLen: help().length,
        };
      `,
      invoke: async () => ({ ok: true, text: "" }),
    });
    assert.equal(escapeCheck.ok, true);
    assert.deepEqual(escapeCheck.result, {
      results: {
        cuaCtor: "EvalError",
        fnCtor: "EvalError",
        evalCall: "EvalError",
        funcCtor: "EvalError",
        dynImport: "BLOCKED",
      },
      proc: "undefined",
      req: "undefined",
      helpLen: COMPUTER_USE_CODE_ACT_HELP.length,
    });
  } finally {
    if (prevSecret === undefined) delete process.env.COMMA_CODE_ACT_TEST_SECRET;
    else process.env.COMMA_CODE_ACT_TEST_SECRET = prevSecret;
  }

  // 3. Post-await synchronous infinite loop (defeats in-process node:vm timeout!) is killed cleanly by parent SIGKILL.
  const postAwaitSyncLoop = await runBrowserCodeAct({
    code: "await sleep(10); while (true) {}",
    timeoutMs: 350,
    invoke: async () => ({ ok: true }),
  });
  assert.equal(postAwaitSyncLoop.ok, false);
  assert.match(String(postAwaitSyncLoop.error), /timed out/i);

  // 4. Post-await microtask starvation loop is killed cleanly by parent SIGKILL.
  const microtaskStorm = await runBrowserCodeAct({
    code: "await sleep(10); while (true) { await Promise.resolve(); }",
    timeoutMs: 350,
    invoke: async () => ({ ok: true }),
  });
  assert.equal(microtaskStorm.ok, false);
  assert.match(String(microtaskStorm.error), /timed out/i);

  // 5. OOM allocation crashes only the disposable 64 MiB child process; parent stays healthy.
  const oomResult = await runBrowserCodeAct({
    code: 'const bag = []; while (true) bag.push("x".repeat(1024 * 1024));',
    timeoutMs: 5_000,
    invoke: async () => ({ ok: true }),
  });
  assert.equal(oomResult.ok, false);
  assert.match(String(oomResult.error), /memory limit|timed out|terminated|RangeError/i);

  // 6. Zero orphan clicks after AbortSignal cancellation (deterministic: aborts inside RPC before returning).
  const orphanCalls: string[] = [];
  const ac = new AbortController();
  const cancelled = await runBrowserCodeAct({
    code: `
      const tab = browser.tab("t1");
      await tab.click("e1");
      await tab.click("e2");
      return "done";
    `,
    timeoutMs: 5_000,
    signal: ac.signal,
    invoke: async (_mod, api, input) => {
      orphanCalls.push(`${api}:${String(input.ref ?? "")}`);
      ac.abort();
      return { tabId: "t1" };
    },
  });
  assert.equal(cancelled.ok, false);
  assert.match(String(cancelled.error), /cancelled/i);
  assert.deepEqual(orphanCalls, ["click:e1"]);

  // 7. Oversized outputs are truncated safely.
  const big = await runBrowserCodeAct({
    code: 'return "x".repeat(300_000);',
    invoke: async () => ({ ok: true }),
  });
  assert.equal(big.ok, true);
  assert.equal(big.truncated, true);
  assert.equal(BROWSER_CODE_ACT_HELP.includes("tab.eval"), true);
});

test("Computer Use Code-Act tracks snapshot_id, handles omitted optional args, rejects partial batch stops, and aborts un-catchably on user stop", async () => {
  assert.equal(extractComputerUseSnapshotId("Computer Use state (ComputerUseNext Snapshot: abc-123)\n<app_state>"), "abc-123");
  assert.equal(extractComputerUseSnapshotId("Computer Use state (Snapshot: w7)\n<app_state>"), "w7");

  const invoked: Array<[string, Record<string, unknown>]> = [];
  let seq = 0;
  const { outcome, state } = await runComputerUseCodeAct({
    code: `
      const s = await cua.getAppState("Notes");
      if (s.text.includes("Submit")) {
        await cua.click(1);
        await cua.typeText("hello", { screenshot: true });
        await cua.scroll(2, "down", { full: true });
        await cua.pressKey("cmd+s");
      }
      return { snap: cua.lastSnapshotId, hasHelp: help().includes("cua.actions") };
    `,
    invoke: async (action, args) => {
      invoked.push([action, args]);
      seq++;
      if (action === "get_app_state") {
        return {
          ok: true,
          image_path: "capture-initial.png",
          text: `Computer Use state (ComputerUseNext Snapshot: snap-${seq})\n<app_state>\n0 window\n1 button Submit\n</app_state>`,
        };
      }
      return {
        ok: true,
        text: `Computer Use state (ComputerUseNext Snapshot: snap-${seq})\n<app_state_diff base="${String(args.snapshot_id)}">\n~ 1 button Submitted\n</app_state_diff>`,
      };
    },
  });

  assert.equal(outcome.ok, true);
  assert.deepEqual(outcome.result, { snap: "snap-5", hasHelp: true });
  assert.equal(outcome.calls, 5);
  assert.deepEqual(invoked, [
    ["get_app_state", { app: "Notes" }],
    ["click", { snapshot_id: "snap-1", element_index: 1 }],
    ["type_text", { snapshot_id: "snap-2", text: "hello", screenshot: true }],
    ["scroll", { snapshot_id: "snap-3", element_index: 2, direction: "down", pages: 1, full: true }],
    ["press_key", { snapshot_id: "snap-4", key: "cmd+s" }],
  ]);
  assert.equal(state.lastImageResult, undefined);

  // Partial batch failure in cua.actions throws instead of silently continuing.
  const { outcome: partialBatch } = await runComputerUseCodeAct({
    code: `
      await cua.getAppState("Notes");
      await cua.actions([{ op: "click", element_index: 1 }, { op: "click", element_index: 99 }]);
      return "should-not-submit";
    `,
    invoke: async (action) => {
      if (action === "get_app_state") {
        return { ok: true, text: "Computer Use state (ComputerUseNext Snapshot: s1)\n<app_state>" };
      }
      return {
        ok: true,
        text: "Batch stopped at step 2/2 (click): elementNotFound 99\nCompleted 1/2 steps.\nComputer Use state (ComputerUseNext Snapshot: s2)",
      };
    },
  });
  assert.equal(partialBatch.ok, false);
  assert.match(String(partialBatch.error), /Batch stopped at step 2\/2/);

  // Real macOS Notch Stop error (`SessionRegistry.stoppedByUserMessage`) kills script immediately even inside try/catch.
  const stopCalls: string[] = [];
  const { outcome: stopped } = await runComputerUseCodeAct({
    code: `
      await cua.getAppState("Notes");
      try {
        await cua.click(1);
      } catch (e) {
        await cua.pressKey("return");
        return "swallowed";
      }
    `,
    invoke: async (action) => {
      stopCalls.push(action);
      if (action === "get_app_state") {
        return { ok: true, text: "Computer Use state (ComputerUseNext Snapshot: s1)\n<app_state>" };
      }
      return {
        ok: false,
        error: "the user stopped this Computer Use session from the notch; ask the user before starting it again",
      };
    },
  });
  assert.equal(stopped.ok, false);
  assert.match(String(stopped.error), /stopped this Computer Use session/i);
  assert.deepEqual(stopCalls, ["get_app_state", "click"]);

  // Socket disconnect user stop message ("Session ended by user") also aborts un-catchably.
  const { outcome: endedByUser } = await runComputerUseCodeAct({
    code: `
      try { await cua.listApps(); } catch { return "swallowed"; }
    `,
    invoke: async () => ({ ok: false, error: "Session ended by user" }),
  });
  assert.equal(endedByUser.ok, false);
  assert.match(String(endedByUser.error), /Session ended by user/);

  // Disallowed lifecycle actions fail cleanly.
  const { outcome: blocked } = await runComputerUseCodeAct({
    code: 'await cua.call("end");',
    invoke: async () => ({ ok: true }),
  });
  assert.equal(blocked.ok, false);
  assert.match(String(blocked.error), /cannot be called from inside a Computer Use script/);
});

test("Computer Use Code-Act forwards cua.hover, cua.click options, and cua.scroll coordinate 4-way", async () => {
  const invoked: Array<[string, Record<string, unknown>]> = [];
  let seq = 0;
  const { outcome } = await runComputerUseCodeAct({
    code: `
      await cua.getAppState("Finder");
      await cua.hover(3);
      await cua.hover({ x: 100, y: 200 }, { screenshot: true });
      await cua.click(5, { button: "right", clicks: 2, modifiers: ["cmd", "shift"] });
      await cua.click({ x: 50, y: 60 }, { modifiers: "opt" });
      await cua.scroll({ x: 300, y: 400 }, "left", 2);
      await cua.scroll({ x: 300, y: 400 }, "right", { full: true });
      return { snap: cua.lastSnapshotId, hasHoverHelp: help().includes("cua.hover") };
    `,
    invoke: async (action, args) => {
      invoked.push([action, args]);
      seq++;
      return { ok: true, text: `Computer Use state (ComputerUseNext Snapshot: s${seq})\n<app_state>` };
    },
  });
  assert.equal(outcome.ok, true);
  assert.deepEqual(outcome.result, { snap: "s7", hasHoverHelp: true });
  assert.deepEqual(invoked, [
    ["get_app_state", { app: "Finder" }],
    ["hover", { snapshot_id: "s1", element_index: 3 }],
    ["hover", { snapshot_id: "s2", x: 100, y: 200, screenshot: true }],
    ["click", { snapshot_id: "s3", element_index: 5, button: "right", clicks: 2, modifiers: ["cmd", "shift"] }],
    ["click", { snapshot_id: "s4", x: 50, y: 60, modifiers: "opt" }],
    ["scroll", { snapshot_id: "s5", x: 300, y: 400, direction: "left", pages: 2 }],
    ["scroll", { snapshot_id: "s6", x: 300, y: 400, direction: "right", pages: 1, full: true }],
  ]);
});

test("Computer Use Code-Act help names only what the platform's Computer Use can do", async () => {
  assert.match(computerUseCodeActHelp("macos"), /cua\.hover/);
  assert.match(computerUseCodeActHelp("macos"), /button\?, clicks\?, modifiers\?/);
  assert.doesNotMatch(computerUseCodeActHelp("windows"), /cua\.hover|button\?|\{ x, y \}, dir/);
  const { outcome } = await runComputerUseCodeAct({
    os: "windows",
    code: `return help().includes("cua.hover");`,
    invoke: async () => ({ ok: true, text: "" }),
  });
  assert.equal(outcome.ok, true);
  assert.equal(outcome.result, false);
});

test("browser Code-Act defaults actions to observe: false, supports ergonomic APIs, @ref/loc targets, and returns open tab summary", async () => {
  const seen: Array<{ api: string; input: Record<string, unknown> }> = [];
  let urlCheckCount = 0;
  let fnCheckCount = 0;
  const outcome = await runBrowserCodeAct({
    code: `
      const tab = await browser.open("https://app.test/start");
      await tab.goto("https://app.test/form");
      await tab.fill("@3", "Ada");
      await tab.selectOption("loc=css:#plan", "pro");
      await tab.click("loc=role:button:Submit", { observe: true });
      await tab.waitForSelector(".done", { timeout: 2500 });
      const urlRes = await tab.waitForURL(/\\/done$/, { timeout: 2500 });
      const fnRes = await tab.waitForFunction(() => window.__ready, { timeout: 2500 });
      const evalRes = await tab.evaluate((x) => x * 2, 21);
      const fetched = await tab.fetch("/api/me");
      return { urlRes, fnRes, evalRes, fetched };
    `,
    invoke: async (_mod, api, input) => {
      seen.push({ api, input });
      if (api === "open-tab") {
        return { target: { tabId: "t-fast", url: input.url, title: "Start" } };
      }
      if (api === "navigate") {
        return { tabId: "t-fast", url: input.url, title: "Form" };
      }
      if (api === "send-cdp-command") {
        const expr = String((input.params as Record<string, unknown>)?.expression ?? "");
        if (expr === "location.href") {
          urlCheckCount++;
          return {
            result: {
              result: { value: urlCheckCount >= 2 ? "https://app.test/done" : "https://app.test/form" },
            },
          };
        }
        if (expr.includes("__ready")) {
          // Verify options object was NOT serialized as arg into the function call.
          assert.equal(expr.includes("timeout"), false);
          fnCheckCount++;
          return { result: { result: { value: fnCheckCount >= 2 } } };
        }
        if (expr.includes("x * 2")) {
          return { result: { result: { value: 42 } } };
        }
        if (expr.includes("window.fetch")) {
          assert.equal(expr.includes("1048576"), true);
          return {
            result: {
              result: { value: { ok: true, status: 200, url: "https://app.test/api/me", body: '{"ok":true}' } },
            },
          };
        }
      }
      return { tabId: "t-fast", url: "https://app.test/done", title: "Done" };
    },
  });

  assert.equal(outcome.ok, true);
  assert.deepEqual(outcome.result, {
    urlRes: { tabId: "t-fast", url: "https://app.test/done", title: "Done" },
    fnRes: true,
    evalRes: 42,
    fetched: { ok: true, status: 200, url: "https://app.test/api/me", body: '{"ok":true}' },
  });
  assert.deepEqual(outcome.tabs, [{ tabId: "t-fast", url: "https://app.test/done", title: "Done" }]);

  const navCall = seen.find((c) => c.api === "navigate");
  assert.equal(navCall?.input.observe, false);
  const fillCall = seen.find((c) => c.api === "fill");
  assert.equal(fillCall?.input.ref, "e3");
  assert.equal(fillCall?.input.observe, false);
  const selectCall = seen.find((c) => c.api === "select");
  assert.equal(selectCall?.input.target, "loc=css:#plan");
  assert.equal(selectCall?.input.observe, false);
  const clickCall = seen.find((c) => c.api === "click");
  assert.equal(clickCall?.input.target, "loc=role:button:Submit");
  assert.equal(clickCall?.input.observe, true);
  const waitCall = seen.find((c) => c.api === "wait");
  assert.equal(waitCall?.input.selector, ".done");
  assert.equal(waitCall?.input.timeoutMs, 2500);
  assert.equal(waitCall?.input.observe, false);
});
