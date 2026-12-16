import { describe, expect, it } from "vitest";
import {
  BROWSER_AGENT_COMMAND_TIMEOUT_MS,
  BROWSER_AGENT_PRESENCE_IDLE_MS,
  BrowserAgentSession,
  parseChord,
  type BrowserAgentPoint,
  type BrowserAgentRefs,
  parseTarget,
} from "../modules/browser-sidebar/agent";
import { ManualMainClock } from "../test-clock";

type Listener = (method: string, params: Record<string, unknown>) => void;
type Answer = (
  params: Record<string, unknown>,
  page: FakePage
) => unknown | Promise<unknown>;

/**
 * A tab's CDP session. Page helper calls are answered by the last line of the
 * evaluated expression (the call after the page script), matched by name.
 */
class FakePage {
  readonly sent: Array<{ method: string; params: Record<string, unknown> }> = [];
  readonly #listeners = new Set<Listener>();
  readonly #answers: Record<string, Answer>;
  readonly #helpers: Record<string, unknown>;

  constructor({
    answers = {},
    helpers = {},
  }: {
    answers?: Record<string, Answer>;
    helpers?: Record<string, unknown>;
  }) {
    this.#answers = answers;
    this.#helpers = {
      snapshot: {
        text: '- button "Save" [e1]',
        title: "Shop",
        url: "https://shop.test/",
        next: 2,
      },
      ...helpers,
    };
  }

  emit(method: string, params: Record<string, unknown> = {}) {
    for (const listener of this.#listeners) listener(method, params);
  }

  calls(method: string) {
    return this.sent.filter((entry) => entry.method === method);
  }

  helperCalls() {
    return this.calls("Runtime.evaluate").map((entry) =>
      String(entry.params.expression).split("\n").at(-1)
    );
  }

  readonly cdp = {
    send: async (method: string, params: Record<string, unknown> = {}) => {
      this.sent.push({ method, params });
      const answer = this.#answers[method];
      if (answer) return answer(params, this);
      switch (method) {
        case "Page.getFrameTree":
          return { frameTree: { frame: { id: "main", loaderId: "doc-1" } } };
        case "Page.createIsolatedWorld":
          return { executionContextId: 7 };
        case "Runtime.evaluate": {
          const call = String(params.expression).split("\n").at(-1)!;
          const name = Object.keys(this.#helpers).find((helper) =>
            call.includes(`__commaAgent.${helper}(`)
          );
          if (call.includes("__commaAgent.element(")) {
            // An element call: `{ value }` of its helper, or null for armClick/focus.
            const helper = Object.keys(this.#helpers).find((key) =>
              call.includes(`__commaAgent.${key}(el`)
            );
            return {
              result: { value: { value: helper ? this.#helpers[helper] : null } },
            };
          }
          return { result: { value: name ? this.#helpers[name] : undefined } };
        }
        default:
          return {};
      }
    },
    onEvent: (listener: Listener) => {
      this.#listeners.add(listener);
      return () => this.#listeners.delete(listener);
    },
  };
}

function session(page: FakePage, refs?: BrowserAgentRefs) {
  const tab = {
    cdp: page.cdp,
    clock: new ManualMainClock(),
    cursor: undefined as BrowserAgentPoint | undefined,
    navigate: async () => undefined,
    platform: "darwin" as const,
    refs,
    tabId: "tab-a",
    title: () => "Shop",
    url: () => "https://shop.test/",
    visible: () => true,
  };
  return { session: new BrowserAgentSession(tab), tab };
}

describe("in-app browser agent session", () => {
  it("stops a batch at the first step that cannot run and still returns the page", async () => {
    const page = new FakePage({
      helpers: {
        resolveFill: { ref: "e1", next: 2 },
      },
      answers: {
        "Runtime.evaluate": (params) => {
          const call = String(params.expression).split("\n").at(-1)!;
          if (call.includes('"text":"Checkout"')) {
            return { result: { value: { error: "target_not_found", next: 2 } } };
          }
          if (call.includes("__commaAgent.resolveFill(")) {
            return { result: { value: { ref: "e1", next: 2 } } };
          }
          if (call.includes("__commaAgent.snapshot(")) {
            return {
              result: {
                value: {
                  text: '- textbox "Search" [e1] value="milk"',
                  title: "Shop",
                  url: "https://shop.test/",
                  next: 2,
                },
              },
            };
          }
          return { result: { value: { value: null } } };
        },
      },
    });
    const { session: agent } = session(page, { document: "doc-1", next: 2 });

    const result = await agent.command("actions", {
      tabId: "tab-a",
      steps: [
        { op: "fill", ref: "e1", text: "milk" },
        { op: "click", target: "text=Checkout" },
        { op: "press", key: "Enter" },
      ],
    });

    expect(result).toMatchObject({
      failedStep: { error: "target_not_found", index: 1, op: "click" },
      snapshot: '- textbox "Search" [e1] value="milk"',
      stepsCompleted: 1,
      url: "https://shop.test/",
    });
    expect(page.calls("Input.insertText")).toEqual([
      { method: "Input.insertText", params: { text: "milk" } },
    ]);
    expect(page.calls("Input.dispatchKeyEvent")).toEqual([]);
  });

  it("holds a dialog that a click opened until the agent answers it", async () => {
    const page = new FakePage({
      helpers: { resolveClick: { ref: "e1", next: 2, x: 40, y: 20 } },
      answers: {
        "Input.dispatchMouseEvent": (params, fake) => {
          if (params.type !== "mousePressed") return {};
          // The page's handler shows confirm(): the press is never acknowledged.
          fake.emit("Page.javascriptDialogOpening", {
            message: "Delete item?",
            type: "confirm",
          });
          return new Promise(() => undefined);
        },
        "Page.handleJavaScriptDialog": (_params, fake) => {
          fake.emit("Page.javascriptDialogClosed");
          return {};
        },
      },
    });
    const { session: agent } = session(page, { document: "doc-1", next: 2 });

    await expect(
      agent.command("click", { tabId: "tab-a", ref: "e1" })
    ).resolves.toEqual({
      dialog: { message: "Delete item?", type: "confirm" },
      tabId: "tab-a",
      title: "Shop",
      url: "https://shop.test/",
    });
    expect(agent.holding).toBe(true);
    // The release would not reach a page that a dialog holds.
    expect(
      page.calls("Input.dispatchMouseEvent").map((entry) => entry.params.type)
    ).toEqual(["mouseMoved", "mousePressed"]);
    await expect(agent.command("snapshot", { tabId: "tab-a" })).resolves.toMatchObject({
      dialog: { message: "Delete item?" },
      error: "dialog_open",
    });

    await expect(
      agent.command("dialog", { tabId: "tab-a", action: "accept" })
    ).resolves.toMatchObject({
      handledDialog: { message: "Delete item?", type: "confirm" },
      snapshot: '- button "Save" [e1]',
    });
    expect(page.calls("Page.handleJavaScriptDialog")).toEqual([
      { method: "Page.handleJavaScriptDialog", params: { accept: true } },
    ]);
    expect(agent.holding).toBe(false);
  });

  it("lets the tab count as focused before its first input, once per session", async () => {
    const page = new FakePage({
      answers: {
        "Runtime.evaluate": (params) => {
          const call = String(params.expression).split("\n").at(-1)!;
          if (call.includes("__commaAgent.resolveFill(")) {
            return { result: { value: { ref: "e1", next: 2 } } };
          }
          if (call.includes("__commaAgent.snapshot(")) {
            return {
              result: {
                value: { next: 2, text: "", title: "Shop", url: "https://shop.test/" },
              },
            };
          }
          return { result: { value: { value: null } } };
        },
      },
    });
    const { session: agent } = session(page, { document: "doc-1", next: 2 });

    await agent.command("actions", {
      tabId: "tab-a",
      steps: [
        { op: "fill", ref: "e1", text: "milk" },
        { op: "press", key: "Enter" },
      ],
    });

    const sent = page.sent
      .map((entry) => entry.method)
      .filter(
        (method) => method.startsWith("Input.") || method.startsWith("Emulation.")
      );
    expect(sent).toEqual([
      "Emulation.setFocusEmulationEnabled",
      "Input.insertText",
      "Input.dispatchKeyEvent",
      "Input.dispatchKeyEvent",
    ]);
  });

  it("says so when a dialog it reported closed before the agent answered", async () => {
    const page = new FakePage({
      helpers: { resolveClick: { ref: "e1", next: 2, x: 40, y: 20 } },
      answers: {
        "Input.dispatchMouseEvent": (params, fake) => {
          if (params.type !== "mousePressed") return {};
          fake.emit("Page.javascriptDialogOpening", {
            message: "Delete item?",
            type: "confirm",
          });
          return new Promise(() => undefined);
        },
      },
    });
    const { session: agent } = session(page, { document: "doc-1", next: 2 });
    await agent.command("click", { tabId: "tab-a", ref: "e1" });
    // The user (or another debugger client) dismisses it.
    page.emit("Page.javascriptDialogClosed");

    expect(agent.holding).toBe(false);
    await expect(
      agent.command("dialog", { tabId: "tab-a", action: "accept" })
    ).resolves.toMatchObject({
      closedDialog: { message: "Delete item?" },
      error: "invalid_input",
    });
    expect(page.calls("Page.handleJavaScriptDialog")).toEqual([]);
  });

  it("points the cursor at the target before clicking, gliding only where the person can see", async () => {
    for (const visible of [true, false]) {
      const page = new FakePage({
        helpers: { resolveClick: { ref: "e1", next: 2, x: 40, y: 20 } },
      });
      const { tab } = session(page, { document: "doc-1", next: 2 });
      const agent = new BrowserAgentSession({ ...tab, visible: () => visible });

      await agent.command("click", { tabId: "tab-a", ref: "e1" });

      const steps = page.sent
        .filter(
          (entry) =>
            entry.method === "Input.dispatchMouseEvent" ||
            String(entry.params.expression)
              .split("\n")
              .at(-1)!
              .startsWith("__commaAgentCursor.moveTo(")
        )
        .map((entry) =>
          entry.method === "Runtime.evaluate"
            ? String(entry.params.expression).split("\n").at(-1)
            : entry.params.type
        );
      expect(steps).toEqual([
        `__commaAgentCursor.moveTo(40, 20, {"animate":${visible},"press":true}, null)`,
        "mouseMoved",
        "mousePressed",
        "mouseReleased",
      ]);
    }
  });

  it("points the cursor at the element it scrolled to", async () => {
    const page = new FakePage({
      helpers: { resolveScrollTo: { ref: "e1", next: 2, point: { x: 40, y: 20 } } },
    });
    const { session: agent } = session(page, { document: "doc-1", next: 2 });

    await agent.command("scroll", { tabId: "tab-a", ref: "e1" });

    const calls = page.helperCalls();
    const scrolled = calls.findIndex((call) =>
      call?.includes("__commaAgent.resolveScrollTo(")
    );
    const pointed = calls.findIndex((call) =>
      call?.includes(
        '__commaAgentCursor.moveTo(40, 20, {"animate":true,"press":false}, null)'
      )
    );
    expect(scrolled).toBeGreaterThanOrEqual(0);
    expect(pointed).toBe(scrolled + 1);
  });

  it("reuses the isolated world and injects page scripts once per document, recovering on navigation", async () => {
    const page = new FakePage({
      helpers: {
        resolveFill: { ref: "e1", next: 2, point: { x: 10, y: 20 } },
        resolveClick: { ref: "e2", next: 3, x: 40, y: 20 },
      },
    });
    const { session: agent } = session(page, { document: "doc-1", next: 2 });

    await agent.command("actions", {
      tabId: "tab-a",
      steps: [
        { op: "fill", ref: "e1", text: "milk" },
        { op: "click", ref: "e2" },
      ],
    });

    expect(page.calls("Page.createIsolatedWorld")).toHaveLength(1);
    const evalsWithPageScript = page
      .calls("Runtime.evaluate")
      .filter((entry) => String(entry.params.expression).includes("__commaAgent ||"));
    expect(evalsWithPageScript).toHaveLength(1);

    // Main-frame navigation invalidates the cached world so the next call recreates it.
    page.emit("Page.frameNavigated", {
      frame: { id: "main", loaderId: "doc-2", url: "https://shop.test/next" },
    });
    await agent.command("snapshot", { tabId: "tab-a" });
    expect(page.calls("Page.createIsolatedWorld")).toHaveLength(2);
  });

  it("starts the cursor of the tab's next document where the last one left it", async () => {
    const page = new FakePage({
      answers: {
        "Runtime.evaluate": (params) => {
          const call = String(params.expression).split("\n").at(-1)!;
          // The cursor stays where Main says it was, or enters a new tab.
          const activate = /^__commaAgentCursor\.activate\([^,]+, (.+), \{.+\}\)$/.exec(
            call
          );
          if (activate) {
            return {
              result: { value: JSON.parse(activate[1]!) ?? { x: 300, y: 200 } },
            };
          }
          if (call.startsWith("__commaAgentCursor.moveTo(")) {
            return { result: { value: { x: 40, y: 20 } } };
          }
          return { result: { value: undefined } };
        },
      },
    });
    const { session: agent, tab } = session(page);

    await agent.command("click", { tabId: "tab-a", x: 40, y: 20 });
    expect(tab.cursor).toEqual({ x: 40, y: 20 });

    // A fresh session on the same tab still starts the cursor where the tab last left it.
    await new BrowserAgentSession(tab).command("snapshot", { tabId: "tab-a" });
    expect(page.helperCalls()).toContain(
      `__commaAgentCursor.activate(${BROWSER_AGENT_PRESENCE_IDLE_MS}, {"x":40,"y":20}, {"mode":"enter"})`
    );
  });

  it("counts a key that opened a dialog as pressed", async () => {
    const page = new FakePage({
      answers: {
        "Input.dispatchKeyEvent": (params, fake) => {
          if (params.type !== "keyDown") return {};
          // Enter submits a form whose handler shows confirm().
          fake.emit("Page.javascriptDialogOpening", {
            message: "Submit?",
            type: "confirm",
          });
          return new Promise(() => undefined);
        },
      },
    });
    const { session: agent } = session(page, { document: "doc-1", next: 2 });

    await expect(
      agent.command("actions", {
        tabId: "tab-a",
        steps: [{ op: "press", key: "Enter" }],
      })
    ).resolves.toMatchObject({
      dialog: { message: "Submit?" },
      stepsCompleted: 1,
    });
    expect(
      page.calls("Input.dispatchKeyEvent").map((entry) => entry.params.type)
    ).toEqual(["keyDown"]);
  });

  it("starts no step after the batch's budget is spent", async () => {
    const clock = new ManualMainClock();
    const page = new FakePage({
      answers: {
        // Each scroll takes four seconds of the page's time.
        "Runtime.evaluate": async (params) => {
          if (String(params.expression).split("\n").at(-1)!.includes("scrollBy(")) {
            await clock.advanceTo(clock.now() + 4_000);
          }
          if (String(params.expression).includes("__commaAgent.snapshot(")) {
            return {
              result: {
                value: { next: 2, text: "", title: "Shop", url: "https://shop.test/" },
              },
            };
          }
          return { result: { value: {} } };
        },
      },
    });
    const agent = new BrowserAgentSession({
      ...session(page).tab,
      clock,
    });

    await expect(
      agent.command("actions", {
        tabId: "tab-a",
        steps: Array.from({ length: 10 }, () => ({ op: "scroll" as const, y: 400 })),
      })
    ).resolves.toMatchObject({
      failedStep: { error: "batch_timeout", index: 5, op: "scroll" },
      stepsCompleted: 5,
    });
  });

  it("fails a navigation whose committed document is Chromium's error page", async () => {
    const page = new FakePage({
      answers: {
        "Runtime.evaluate": () => ({ result: { value: true } }),
      },
    });
    const { tab } = session(page);
    const agent = new BrowserAgentSession({
      ...tab,
      // The error page commits while the load has not reported its error yet.
      navigate: () => {
        page.emit("Page.frameNavigated", {
          frame: {
            id: "main",
            loaderId: "doc-2",
            unreachableUrl: "https://unreachable.test/",
            url: "chrome-error://chromewebdata/",
          },
        });
        return new Promise(() => undefined);
      },
    });

    await expect(
      agent.command("navigate", { tabId: "tab-a", url: "https://unreachable.test/" })
    ).resolves.toMatchObject({
      error: "browser_operation_failed",
      message: "https://unreachable.test/ could not be loaded.",
    });
  });

  it("refuses a ref that an earlier document issued without touching the page", async () => {
    const page = new FakePage({});
    const { session: agent, tab } = session(page, { document: "doc-0", next: 9 });

    await expect(
      agent.command("click", { tabId: "tab-a", ref: "e3" })
    ).resolves.toEqual({
      error: "stale_element",
      tabId: "tab-a",
    });
    // Only the page's "agent at work" edge was drawn once on entry: no element was looked up.
    expect(page.helperCalls()).toEqual([
      `__commaAgentCursor.activate(${BROWSER_AGENT_PRESENCE_IDLE_MS}, null, {"mode":"enter"})`,
    ]);

    // A snapshot of the new document issues refs after the old ones.
    await agent.command("snapshot", { tabId: "tab-a" });
    expect(page.helperCalls().filter((call) => !call?.includes("activate("))).toEqual([
      expect.stringContaining('"next":9,"reset":true'),
    ]);
    expect(tab.refs).toEqual({ document: "doc-1", next: 2 });
  });

  it("presses ControlOrMeta as the platform's shortcut modifier", () => {
    expect(parseChord("ControlOrMeta+a", "darwin")).toMatchObject({
      mask: 4,
      modifiers: [{ key: "Meta" }],
    });
    expect(parseChord("ControlOrMeta+a", "win32")).toMatchObject({
      mask: 2,
      modifiers: [{ key: "Control" }],
    });
  });

  it("retries pre-execution stale context errors but never replays mid-execution destruction", async () => {
    let staleSnapshotCalls = 0;
    const stalePage = new FakePage({
      answers: {
        "Runtime.evaluate": (params) => {
          const expr = String(params.expression ?? "");
          if (expr.includes("__commaAgent.snapshot(")) {
            staleSnapshotCalls += 1;
            if (staleSnapshotCalls === 1) {
              throw new Error("Cannot find context with specified id");
            }
            return {
              result: {
                value: {
                  next: 2,
                  text: 'button "OK" [e1]',
                  title: "Recovered",
                  truncated: false,
                  url: "https://example.test/",
                },
              },
            };
          }
          return { result: { value: true } };
        },
      },
    });
    const { session: recovered } = session(stalePage);
    await expect(
      recovered.command("snapshot", { tabId: "tab-a" })
    ).resolves.toMatchObject({
      snapshot: 'button "OK" [e1]',
      title: "Recovered",
    });
    expect(staleSnapshotCalls).toBe(2);

    let destroyedSelectCalls = 0;
    const destroyedPage = new FakePage({
      answers: {
        "Runtime.evaluate": (params) => {
          const expr = String(params.expression ?? "");
          if (expr.includes("__commaAgent.resolveSelect(")) {
            destroyedSelectCalls += 1;
            throw new Error("Execution context was destroyed.");
          }
          return { result: { value: true } };
        },
      },
    });
    const { session: nonReplayed } = session(destroyedPage);
    await expect(
      nonReplayed.command("select", { tabId: "tab-a", target: "#plan", value: "pro" })
    ).resolves.toMatchObject({
      error: "browser_operation_failed",
    });
    expect(destroyedSelectCalls).toBe(1);
  });

  it("arms top-frame new-document cursor presence once without churning scripts on cursor move, and removes scripts on deactivate", async () => {
    const clock = new ManualMainClock();
    let nextScriptId = 1;
    const page = new FakePage({
      answers: {
        "Page.addScriptToEvaluateOnNewDocument": () => ({
          identifier: `script-${nextScriptId++}`,
        }),
        "Runtime.evaluate": (params) => {
          const call = String(params.expression).split("\n").at(-1)!;
          const activate = /^__commaAgentCursor\.activate\([^,]+, (.+), \{.+\}\)$/.exec(
            call
          );
          if (activate) {
            return {
              result: { value: JSON.parse(activate[1]!) ?? { x: 300, y: 200 } },
            };
          }
          if (call.startsWith("__commaAgentCursor.moveTo(")) {
            return { result: { value: { x: 40, y: 20 } } };
          }
          if (call.includes("__commaAgent.snapshot(")) {
            return {
              result: {
                value: {
                  next: 2,
                  text: '- button "Save" [e1]',
                  title: "Shop",
                  url: "https://shop.test/",
                },
              },
            };
          }
          return { result: { value: true } };
        },
      },
    });
    const { tab } = session(page);
    const agentTab = { ...tab, clock };
    const agent = new BrowserAgentSession(agentTab);

    await agent.command("click", { tabId: "tab-a", x: 40, y: 20 });

    const added = page.calls("Page.addScriptToEvaluateOnNewDocument");
    // Exactly 2 scripts: cursor boot script + steady presence script (no churn on moveTo).
    expect(added).toHaveLength(2);
    expect(page.calls("Page.removeScriptToEvaluateOnNewDocument")).toHaveLength(0);
    // Boot script installs cursor.js in the top frame of the isolated world once.
    const bootScripts = added.filter((entry) =>
      String(entry.params.source).includes("comma-agent-cursor")
    );
    expect(bootScripts).toHaveLength(1);
    expect(bootScripts[0]!.params.worldName).toBe("comma-agent");
    expect(String(bootScripts[0]!.params.source)).toContain("window === window.top");
    expect(agentTab.cursor).toEqual({ x: 40, y: 20 });

    // Persistent session must survive past one command timeout and reuse boot/presence scripts.
    await clock.advanceTo(clock.now() + BROWSER_AGENT_COMMAND_TIMEOUT_MS + 5_000);
    await expect(agent.command("snapshot", { tabId: "tab-a" })).resolves.toMatchObject({
      snapshot: '- button "Save" [e1]',
    });
    expect(page.calls("Page.addScriptToEvaluateOnNewDocument")).toHaveLength(2);

    await agent.deactivatePresence();

    const removedIds = page
      .calls("Page.removeScriptToEvaluateOnNewDocument")
      .map((entry) => entry.params.identifier);
    expect(removedIds).toContain("script-1");
    expect(removedIds).toContain("script-2");
    expect(
      page.helperCalls().some((call) => call?.includes("__commaAgentCursor.deactivate"))
    ).toBe(true);
  });

  it("retries cursor evaluation when navigation destroys the context or swaps the main frame", async () => {
    let evalAttempt = 0;
    let worldAttempt = 0;
    let frameTreeCount = 0;
    const page = new FakePage({
      answers: {
        "Page.getFrameTree": () => {
          frameTreeCount += 1;
          return {
            frameTree: {
              frame: {
                id: frameTreeCount === 1 ? "main-1" : "main-2",
                loaderId: frameTreeCount === 1 ? "doc-1" : "doc-2",
              },
            },
          };
        },
        "Page.createIsolatedWorld": (params) => {
          worldAttempt += 1;
          if (worldAttempt === 2 && params.frameId === "main-1") {
            throw new Error("No frame for given id found");
          }
          return { executionContextId: 10 + worldAttempt };
        },
        "Runtime.evaluate": (params) => {
          const call = String(params.expression).split("\n").at(-1)!;
          if (call.startsWith("__commaAgentCursor.activate(")) {
            evalAttempt += 1;
            if (evalAttempt === 1) {
              throw new Error("Execution context was destroyed.");
            }
            return { result: { value: { x: 222, y: 111 } } };
          }
          if (call.includes("__commaAgent.snapshot(")) {
            return {
              result: {
                value: {
                  next: 2,
                  text: '- heading "Ready"',
                  title: "Shop",
                  url: "https://shop.test/",
                },
              },
            };
          }
          return { result: { value: undefined } };
        },
      },
    });
    const { session: agent, tab } = session(page);

    await expect(agent.command("snapshot", { tabId: "tab-a" })).resolves.toMatchObject({
      snapshot: '- heading "Ready"',
    });
    expect(frameTreeCount).toBe(2);
    expect(tab.cursor).toEqual({ x: 222, y: 111 });
  });

  it("brackets synthetic CDP Input.* dispatches with onInputDispatch(true/false)", async () => {
    const events: string[] = [];
    const page = new FakePage({
      answers: {
        "Input.dispatchMouseEvent": (params) => {
          events.push(`cdp:mouse:${String(params.type)}`);
          return {};
        },
        "Input.dispatchKeyEvent": (params) => {
          events.push(`cdp:key:${String(params.type)}`);
          return {};
        },
      },
    });
    const { tab } = session(page);
    const agent = new BrowserAgentSession({
      ...tab,
      onInputDispatch: (active) => {
        events.push(`dispatch:${active}`);
      },
    });

    await agent.command("click", { tabId: "tab-a", x: 40, y: 20 });
    await agent.command("press", { tabId: "tab-a", key: "Enter" });

    expect(events).toEqual([
      "dispatch:true",
      "cdp:mouse:mouseMoved",
      "dispatch:false",
      "dispatch:true",
      "cdp:mouse:mousePressed",
      "dispatch:false",
      "dispatch:true",
      "cdp:mouse:mouseReleased",
      "dispatch:false",
      "dispatch:true",
      "cdp:key:keyDown",
      "dispatch:false",
      "dispatch:true",
      "cdp:key:keyUp",
      "dispatch:false",
    ]);
  });

  it("propagates user_took_control as top-level error when takeover interrupts #settle or #observe in #receipt", async () => {
    const clock = new ManualMainClock();
    const page = new FakePage({
      answers: {
        "Input.dispatchMouseEvent": (params) => {
          if (params.type === "mouseReleased") {
            // Click starts a navigation so #receipt enters #settle waiting on navigating phase.
            page.emit("Page.frameStartedLoading", { frameId: "main" });
          }
          return {};
        },
      },
    });
    const { tab } = session(page);
    const agent = new BrowserAgentSession({ ...tab, clock });
    const pendingClick = agent.command("click", { tabId: "tab-a", x: 40, y: 20 });
    await clock.advanceTo(clock.now() + 20);
    await agent.abortForUserTakeover();
    await expect(pendingClick).resolves.toMatchObject({
      error: "user_took_control",
      tabId: "tab-a",
    });

    // Also verify takeover during #observe inside #receipt returns top-level error, not snapshotError.
    let releaseObserve!: (value: unknown) => void;
    const observePage = new FakePage({
      answers: {
        "Runtime.evaluate": (params) => {
          const expr = String(params.expression ?? "");
          if (expr.includes("__commaAgent.snapshot(")) {
            return new Promise((resolve) => {
              releaseObserve = resolve;
            });
          }
          return { result: { value: true } };
        },
      },
    });
    const { tab: tab2 } = session(observePage);
    const agent2 = new BrowserAgentSession({ ...tab2, clock });
    const pendingClick2 = agent2.command("click", { tabId: "tab-a", x: 40, y: 20 });
    await clock.advanceTo(clock.now() + 20);
    await agent2.abortForUserTakeover();
    releaseObserve({
      result: { value: { next: 2, text: "stale", url: "https://a.test" } },
    });
    await expect(pendingClick2).resolves.toMatchObject({
      error: "user_took_control",
      tabId: "tab-a",
    });
  });

  it("skips snapshot observation when observe: false and cuts redundant CDP calls across a 5-step form", async () => {
    const page = new FakePage({
      helpers: {
        resolveFill: { ref: "e1", next: 2, point: { x: 20, y: 30 } },
        resolveSelect: { ref: "e2", next: 3, point: { x: 20, y: 60 } },
        resolveClick: { ref: "e3", next: 4, x: 40, y: 90 },
      },
      answers: {
        "Page.addScriptToEvaluateOnNewDocument": () => ({ identifier: "s-1" }),
      },
    });
    const { session: agent } = session(page, { document: "doc-1", next: 4 });

    const r1 = await agent.command("fill", {
      tabId: "tab-a",
      ref: "e1",
      text: "Ada",
      observe: false,
    });
    const r2 = await agent.command("fill", {
      tabId: "tab-a",
      ref: "e1",
      text: "ada@example.test",
      observe: false,
    });
    const r3 = await agent.command("fill", {
      tabId: "tab-a",
      ref: "e1",
      text: "123",
      observe: false,
    });
    const r4 = await agent.command("select", {
      tabId: "tab-a",
      ref: "e2",
      value: "pro",
      observe: false,
    });
    const r5 = await agent.command("click", {
      tabId: "tab-a",
      ref: "e3",
      observe: false,
    });

    expect(r1).toEqual({ tabId: "tab-a", title: "Shop", url: "https://shop.test/" });
    expect(r2).not.toHaveProperty("snapshot");
    expect(r3).not.toHaveProperty("snapshot");
    expect(r4).not.toHaveProperty("snapshot");
    expect(r5).not.toHaveProperty("snapshot");
    expect(
      page.helperCalls().filter((c) => c?.includes("__commaAgent.snapshot("))
    ).toHaveLength(0);
    expect(
      page.helperCalls().filter((c) => c?.includes("__commaAgentCursor.activate("))
    ).toHaveLength(1);
    expect(page.calls("Page.removeScriptToEvaluateOnNewDocument")).toHaveLength(0);
    expect(page.sent.length).toBeLessThanOrEqual(25);
  });

  it("wakes #settle immediately on Page.domContentEventFired without waiting for a 100ms poll", async () => {
    const clock = new ManualMainClock();
    const startedAt = clock.now();
    let releaseSent!: () => void;
    const reachedSettle = new Promise<void>((resolve) => {
      releaseSent = resolve;
    });
    const page = new FakePage({
      answers: {
        "Input.dispatchMouseEvent": (params) => {
          if (params.type === "mouseReleased") {
            page.emit("Page.frameStartedLoading", { frameId: "main" });
            releaseSent();
          }
          return {};
        },
      },
    });
    const { tab } = session(page);
    const agent = new BrowserAgentSession({ ...tab, clock });
    const pending = agent.command("click", {
      tabId: "tab-a",
      x: 40,
      y: 20,
      observe: false,
    });
    await reachedSettle;
    // Flush microtasks so #receipt enters #settle's #sleepAbortable.
    for (let i = 0; i < 6; i++) await Promise.resolve();
    page.emit("Page.frameNavigated", {
      frame: { id: "main", loaderId: "doc-2", url: "https://shop.test/done" },
    });
    page.emit("Page.domContentEventFired", {});
    // Clock never advanced: event-driven wakeup resolves immediately at startedAt.
    await expect(pending).resolves.toEqual({
      tabId: "tab-a",
      title: "Shop",
      url: "https://shop.test/",
    });
    expect(clock.now()).toBe(startedAt);
  });

  it("aborts Main-side missing-target retries immediately on abortForUserTakeover without mutating the page", async () => {
    const clock = new ManualMainClock();
    let resolveAttempts = 0;
    let pageState = { value: "initial", focused: false, scrollY: 0 };
    let enteredRetry!: () => void;
    const retryStarted = new Promise<void>((resolve) => {
      enteredRetry = resolve;
    });
    const page = new FakePage({
      answers: {
        "Runtime.evaluate": (params) => {
          const call = String(params.expression).split("\n").at(-1)!;
          if (call.includes("__commaAgent.resolveFill(")) {
            resolveAttempts += 1;
            if (resolveAttempts === 1) {
              enteredRetry();
              return {
                result: {
                  value: {
                    error: "target_not_found",
                    next: 2,
                    idleMs: 20,
                    readyState: "complete",
                  },
                },
              };
            }
            // Should never reach a second attempt after takeover.
            pageState = { value: "mutated", focused: true, scrollY: 120 };
            return { result: { value: { ref: "e1", next: 2 } } };
          }
          return { result: { value: true } };
        },
      },
    });
    const { tab } = session(page);
    const agent = new BrowserAgentSession({ ...tab, clock });
    const pendingFill = agent.command("fill", {
      tabId: "tab-a",
      target: "#late-input",
      text: "should-not-type",
      observe: false,
    });
    await retryStarted;
    await agent.abortForUserTakeover();
    await expect(pendingFill).resolves.toMatchObject({
      error: "user_took_control",
      tabId: "tab-a",
    });
    expect(resolveAttempts).toBe(1);
    expect(pageState).toEqual({ value: "initial", focused: false, scrollY: 0 });
    expect(page.calls("Input.insertText")).toEqual([]);
  });

  it("parses @12 and loc=role/css/href targets alongside existing target syntax", () => {
    expect(parseTarget("@12")).toEqual({ ref: "e12" });
    expect(parseTarget("@e12")).toEqual({ ref: "e12" });
    expect(parseTarget("loc=role:button:Save")).toEqual({
      role: "button",
      name: "Save",
    });
    expect(parseTarget('loc=role:button[name="Sign in"]')).toEqual({
      role: "button",
      name: "Sign in",
    });
    expect(parseTarget("loc=css:#submit-btn")).toEqual({ selector: "#submit-btn" });
    expect(parseTarget("loc=href:/pricing")).toEqual({ href: "/pricing" });
  });
});
