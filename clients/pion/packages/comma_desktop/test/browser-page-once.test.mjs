// node --test clients/pion/packages/comma_desktop/test/browser-page-once.test.mjs
//
// Dual-world sidebar browser preload isolation and DOM named-access hardening:
// - Page world (`browser_page_preload` + `browser_page_once.js`): zero nonces, zero privileged channels; uses
//   `Symbol.for("comma.pagePreloaded")` so HTML named access (`<html id="...">`) cannot clobber it; re-running on
//   `document.open()` drops the bridge again and only re-attaches app-links listeners.
// - Isolated world `invar-app` (`browser_isolated_preload`): holds Agent (`Symbol.for("comma.agentHost")`), Meet
//   (`Symbol.for("comma.meeting")`, inert stub on non-Meet pages), and Element Inspector (`Symbol.for("comma.inspect")`)
//   under `Symbol.for("comma.isolatedPreloaded")` in a separate JS realm sharing the DOM; immune to page-world &
//   same-origin popup `window.opener` poisoning (B1) and HTML `id` clobbering (P1-1 / P2-1).
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { createContext, runInContext } from "node:vm";
import { AGENT, MEET, realm, tabIsolatedPreload, tabPagePreload } from "./browser-preload.mjs";

const src = (name) => readFileSync(new URL(`../src/${name}`, import.meta.url), "utf8");
const tell = src("browser_agent_tell.js");

// Extract production host-to-isolated-world script expressions directly from src/*.pion so any regression in the
// real Pion call wrappers (e.g. removing try/catch or changing Symbol lookup) fails these Node behavioral tests.
function pionTerms(expr) {
  const out = [];
  let i = 0;
  const n = expr.length;
  while (i < n) {
    const c = expr[i];
    if (c === " " || c === "+") {
      i++;
      continue;
    }
    if (c === '"') {
      let s = "";
      i++;
      for (; i < n && expr[i] !== '"'; i++) {
        if (expr[i] === "\\") {
          const e = expr[++i];
          if (e === '"' || e === "\\") s += e;
          else if (e === "n") s += "\n";
          else throw new Error("escape not handled: \\" + e);
        } else {
          s += expr[i];
        }
      }
      if (expr[i] !== '"') throw new Error("unterminated literal");
      i++;
      out.push({ lit: s });
      continue;
    }
    let depth = 0;
    let j = i;
    let quoted = false;
    for (; j < n; j++) {
      const d = expr[j];
      if (quoted) {
        if (d === "\\") j++;
        else if (d === '"') quoted = false;
        continue;
      }
      if (d === '"') quoted = true;
      else if (d === "(") depth++;
      else if (d === ")") depth--;
      else if (d === "+" && depth === 0) break;
    }
    out.push({ expr: expr.slice(i, j).trim() });
    i = j;
  }
  return out;
}

function pionExpression(text, head, tail = "") {
  const at = text.indexOf(head);
  if (at < 0 || text.indexOf(head, at + 1) >= 0) throw new Error("not exactly once: " + head);
  let line = text.slice(at + head.length, text.indexOf("\n", at + head.length));
  if (tail) {
    if (!line.endsWith(tail)) throw new Error("line of " + head + " does not end with " + tail);
    line = line.slice(0, line.length - tail.length);
  }
  return line;
}

const buildPionScript = (expr, values) =>
  pionTerms(expr)
    .map((t) => {
      if ("lit" in t) return t.lit;
      if (!(t.expr in values)) throw new Error("operand not named: " + t.expr);
      return values[t.expr];
    })
    .join("");

const unwrapIsolatedCall = (s) => {
  const m = s.match(/^(?:let _ = )?(?:v\.view|view|[a-z_.]+)\.isolated_script\((.*)\)$/);
  return m ? m[1] : s;
};

const agentPion = src("browser_agent.pion");
const meetingPion = src("browser_meeting.pion");
const inspectPion = src("browser_inspect.pion");
const agentExpr = pionExpression(agentPion, "  v.view.isolated_script(", ")");
const meetExpr = pionExpression(meetingPion, "      v.view.isolated_script(", ")");
const inspectStartExpr = unwrapIsolatedCall(pionExpression(inspectPion, "  self.live.set(tab, BrowserInspecting::{ gen: self.gen, told })\n  "));
const inspectCancelExpr = unwrapIsolatedCall(pionExpression(inspectPion, "  let _ = self.live.remove(tab)\n  let _ = self.placed.remove(tab)\n  "));
const inspectHighlightExpr = pionExpression(inspectPion, "let browser_inspector_highlight : String = ");
const inspectRectExpr = pionExpression(inspectPion, "let browser_inspector_rect : String = ");

// Models HTML's named access on Window: `window.X` (string keys only) falls back to the element whose id is X when X
// is not an own property of the window (the DOM is shared across all script worlds). Symbol keys are unaffected.
const named = (r, ids) =>
  r.run(`{const ids=new Set(${JSON.stringify(ids)});const ctl=()=>({nodeType:1,localName:"input"});
    const el=(id)=>({nodeType:1,id,run:ctl(),ask:ctl(),start:ctl(),cancel:ctl(),highlight:ctl(),rect:ctl(),toString(){return "[object HTMLFormElement]"}});
    Object.setPrototypeOf(Object.getPrototypeOf(globalThis)||globalThis,new Proxy(Object.create(null),{get:(t,k)=>typeof k==="string"&&ids.has(k)?el(k):undefined,has:(t,k)=>typeof k==="string"&&ids.has(k)}));}`);
const words = (r) =>
  r.said.map((w) => {
    try {
      return JSON.parse(w);
    } catch {
      return w;
    }
  });

// Real host-side isolated script calls synthesized directly from src/*.pion.
const hostAgentScript = (nonce, req, op, opts) =>
  buildPionScript(agentExpr, {
    "t.nonce": nonce,
    "req.to_string()": String(req),
    "comma_protocol::encode(json::Json::str(name))": JSON.stringify(op),
    "comma_protocol::encode(opts)": typeof opts === "string" ? opts : JSON.stringify(opts),
  });
const hostMeetingScript = (nonce, req) =>
  buildPionScript(meetExpr, {
    "browser_meeting_tab(tab).nonce": nonce,
    "req.to_string()": String(req),
  });
const hostInspectStartScript = (nonce, gen) =>
  buildPionScript(inspectStartExpr, {
    "self.nonce": nonce,
    "self.gen.to_string()": String(gen),
  });
const hostInspectCancelScript = () => buildPionScript(inspectCancelExpr, {});
const hostInspectHighlightScript = () => buildPionScript(inspectHighlightExpr, {});
const hostInspectRectScript = () => buildPionScript(inspectRectExpr, {});

// What a page may have done to its window before the page-world preload runs in it again (`document.open()`).
const listens = `JSON.stringify=((own)=>(v)=>{const s=own(v);heard.push(String(s));return s})(JSON.stringify);`;
const ways = {
  "as it is": "",
  "another `JSON.stringify`": listens,
  "a `globalThis` of its own": listens + "window.globalThis={[Symbol.for('comma.pagePreloaded')]:false,invarHost:{post:(words)=>heard.push('post '+words)},top:window,self:window,addEventListener(){},document:window.document,performance:window.performance,location:window.location};",
  "a `globalThis` that says nothing ran": listens + "{const w=window;w.globalThis=new Proxy(w,{get:(t,k)=>k===Symbol.for('comma.pagePreloaded')?undefined:Reflect.get(w,k),defineProperty:()=>true,deleteProperty:()=>true})}",
  "a `bind` that keeps what it is bound to": listens + "Function.prototype.bind=function(to){heard.push('bind '+typeof to?.post);if(typeof to?.post==='function')window.kept=to;return ()=>{}};",
  "an `Object.defineProperty`, `Reflect` and `addEventListener` of its own": listens + "Object.defineProperty=Reflect.apply=(...given)=>{heard.push('given '+typeof given[2]);return given[0]};addEventListener=()=>heard.push('listens');",
  "the marks written over": listens + "const k=Symbol.for('comma.pagePreloaded');try{window[k]=false}catch{};try{delete window[k]}catch{};try{Object.defineProperty(window,k,{value:undefined})}catch{};",
};

for (const origin of ["https://shop.example", "https://meet.google.com"]) {
  for (const [name, change] of Object.entries(ways)) {
    test(`page world re-run after document.open() leaves no bridge and re-attaches only app-links: ${origin}, ${name}`, () => {
      const page = realm({ origin });
      const preload = tabPagePreload();
      page.keep();
      page.preload(preload);
      assert.equal(page.run('typeof window[Symbol.for("comma.agentHost")] + typeof window[Symbol.for("comma.meeting")] + typeof window[Symbol.for("comma.inspect")]'), "undefinedundefinedundefined");
      const firstCount = page.said.length;
      const hung = page.listeners.length;
      page.run(change);
      page.preload(preload);
      assert.deepEqual(page.heard(), []);
      assert.equal(page.said.length, firstCount, "nothing said again");
      assert.equal(page.run("typeof window.invarHost + typeof window.mbuiHost + typeof window.kept"), "undefinedundefinedundefined");
      assert.deepEqual(page.listeners.slice(hung), ["click", "auxclick"], "what stops an App's address is hung again");
    });
  }
}

test("isolated world preload runs once per window (document.open() re-run does not throw or re-speak)", () => {
  for (const origin of ["https://shop.example", "https://meet.google.com"]) {
    const iso = realm({ origin });
    const preload = tabIsolatedPreload();
    iso.preload(preload);
    const first = iso.said.map((w) => JSON.parse(w));
    assert.ok(first.some((w) => w.nonce === AGENT), "agent spoke once");
    assert.equal(first.some((w) => w.nonce === MEET), origin === "https://meet.google.com", "meet spoke only on meet.google.com");
    assert.equal(iso.run("typeof window.invarHost + typeof window.mbuiHost"), "undefinedundefined");
    // Re-running isolated preload on the same window (WebKit document.open()) must not throw or re-speak.
    iso.preload(preload);
    assert.equal(iso.said.length, first.length, "isolated preload speaks nothing on re-run");
    assert.equal(iso.run("typeof window.invarHost + typeof window.mbuiHost"), "undefinedundefined");
  }
});

// B1 adversarial dual-world test (P2-2 fixed): poisons page world WITHOUT setting the isolated once-guard,
// plus a negative control proving that mis-running the isolated preload in the poisoned page realm DOES leak.
test("B1 adversarial dual-world: full page-world poisoning before document start leaks 0 nonces and negative control proves trap is live", () => {
  const sharedDocument = {
    readyState: "complete",
    baseURI: "https://meet.google.com/abc-defg-hij",
    addEventListener() {},
    documentElement: { append() {} },
    querySelectorAll: () => [],
    createElement: () => ({ style: {}, append() {}, attachShadow: () => ({ append() {} }) }),
  };
  const poison = `
    JSON.stringify = ((own) => (v) => { const s = own(v); heard.push("stringify:" + s); return s; })(JSON.stringify);
    Object.prototype.toJSON = function () { heard.push("toJSON:" + String(this && this.nonce)); return this; };
    Function.prototype.bind = function (to) { if (to && typeof to.post === "function") heard.push("bind:bridge"); return () => {}; };
    window[Symbol.for("comma.pagePreloaded")] = () => heard.push("preloaded");
    window.__commaAgentHost = { run(...a) { heard.push("agent:" + a.join(",")); } };
    window.__commaMeeting = { ask(...a) { heard.push("meeting:" + a.join(",")); } };
    window.__commaElementInspector = { start(...a) { heard.push("inspect:" + a.join(",")); } };
  `;

  // Negative control: if isolated preload were mistakenly run in the poisoned page realm, the trap MUST fire.
  const broken = realm({ origin: "https://meet.google.com", sharedDocument });
  broken.keep();
  broken.run(poison);
  broken.preload(tabIsolatedPreload());
  assert.ok(broken.heard().some((s) => s.includes(AGENT)), "negative control: poisoned page realm catches isolated preload if world separation breaks");

  // Real dual-world execution: page world and isolated world are separate JS realms sharing the DOM.
  const page = realm({ origin: "https://meet.google.com", sharedDocument });
  const iso = realm({ origin: "https://meet.google.com", sharedDocument });
  page.keep();
  page.run(poison);

  page.preload(tabPagePreload());
  iso.preload(tabIsolatedPreload());

  iso.run(hostAgentScript(AGENT, 7, "abort", { req: 0 }));
  iso.run(hostMeetingScript(MEET, 1));
  iso.run(hostInspectStartScript("pick-secret-nonce", 1));
  iso.timers.at(-1)();

  const pageHeard = page.heard();
  assert.equal(pageHeard.filter((s) => s.includes(AGENT)).length, 0, "0 agent nonce leaks into poisoned page world");
  assert.equal(pageHeard.filter((s) => s.includes(MEET)).length, 0, "0 meeting nonce leaks into poisoned page world");
  assert.equal(pageHeard.filter((s) => s.includes("pick-secret-nonce")).length, 0, "0 inspector nonce leaks into poisoned page world");
  assert.equal(pageHeard.filter((s) => s.startsWith("bind:")).length, 0, "page world never captured bridge via bind");

  const isoMsgs = words(iso);
  assert.ok(isoMsgs.some((m) => m.commaAgent === 1 && m.nonce === AGENT && m.req === 7 && m.result === true));
  assert.ok(isoMsgs.some((m) => m.commaMeeting === 1 && m.nonce === MEET && m.req === 1));
  assert.ok(isoMsgs.some((m) => m.commaInspector === 1 && m.nonce === "pick-secret-nonce" && m.status === "cancelled"));
  assert.equal(page.said.filter((w) => w.includes(AGENT) || w.includes(MEET) || w.includes("pick-secret-nonce")).length, 0);
});

// --- P1-1 / P2-1 adversarial regressions (HTML named access on Window & exception-free host invocation) ---

test("model check: a string name with no own property falls to the element of that id; own properties and Symbol keys do not", () => {
  const r = realm();
  named(r, ["__x", "comma.isolatedPreloaded"]);
  assert.equal(r.run("typeof window.__x"), "object");
  assert.equal(r.run("typeof window.__y"), "undefined");
  assert.equal(r.run('typeof window[Symbol.for("comma.isolatedPreloaded")]'), "undefined");
  r.run("Object.defineProperty(window,'__x',{value:1})");
  assert.equal(r.run("window.__x"), 1);
});

test("P2-1 / F-A: isolated preload installs although HTML elements are named after once-marks or host globals", () => {
  const iso = realm();
  named(iso, ["__commaIsolatedPreloaded", "comma.isolatedPreloaded", "__commaAgentHost", "__commaElementInspector", "__commaMeeting", "comma.agentHost", "comma.inspect", "comma.meeting"]);
  iso.preload(tabIsolatedPreload());
  const said = words(iso);
  assert.equal(iso.run("typeof window.invarHost"), "undefined", "bridge taken from the window");
  assert.ok(said.some((w) => w.commaAgent === 1 && w.state === "start"), "agent says its start");
  assert.equal(iso.run('!!Object.getOwnPropertyDescriptor(window, Symbol.for("comma.agentHost"))'), true, "agentHost own Symbol property");
  assert.equal(iso.run('!!Object.getOwnPropertyDescriptor(window, Symbol.for("comma.inspect"))'), true, "inspect own Symbol property");
  assert.equal(iso.run('!!Object.getOwnPropertyDescriptor(window, Symbol.for("comma.meeting"))'), true, "meeting own Symbol property even on non-Meet page");
});

test("P1-1 / F-A/F-B: production Pion isolated scripts never throw even if HTML elements clobber names, preload never ran, or host keys throw", () => {
  const PICK = "a1b2c3d4e5f60718293a4b5c6d7e8f90";
  const SECRET = "S3CRET-fill-text-7f3a";
  const allScripts = {
    agent_abort: hostAgentScript(AGENT, 7, "abort", { req: 0, controlGen: 1, taken: false }),
    agent_fill: hostAgentScript(AGENT, 8, "fill", { refs: { next: 1, reset: true }, target: { selector: "#i1" }, text: SECRET, expectDoc: "1:0.5" }),
    meeting_ask: hostMeetingScript(MEET, 5),
    inspector_start: hostInspectStartScript(PICK, 3),
    inspector_cancel: hostInspectCancelScript(),
    inspector_highlight: hostInspectHighlightScript(),
    inspector_rect: hostInspectRectScript(),
  };
  for (const [k, s] of Object.entries(allScripts)) {
    new Function(s);
    assert.ok(s.length > 40, k);
  }
  assert.ok(allScripts.agent_fill.includes(SECRET) && allScripts.agent_fill.includes(AGENT));
  assert.ok(allScripts.meeting_ask.includes(MEET));
  assert.ok(allScripts.inspector_start.includes(PICK));

  // Case 1: preload ran with HTML elements present; another document's fill is refused as document_changed.
  const iso = realm();
  named(iso, ["__commaIsolatedPreloaded", "__commaAgentHost", "__commaMeeting", "__commaElementInspector", "comma.agentHost", "comma.meeting", "comma.inspect"]);
  iso.preload(tabIsolatedPreload());
  iso.said.length = 0;
  assert.doesNotThrow(() => iso.run(allScripts.agent_fill));
  assert.deepEqual(words(iso).map((w) => w.result), [{ error: "document_changed" }]);
  assert.equal(iso.said.filter((w) => w.includes(SECRET)).length, 0, "fill text never echoed back");
  for (const k of ["meeting_ask", "inspector_start", "inspector_highlight", "inspector_rect", "inspector_cancel"]) {
    assert.doesNotThrow(() => iso.run(allScripts[k]), k);
  }

  // Case 2: even in a bare realm where NO preload ran at all (e.g. error/blank page), wrapped host scripts never throw.
  const bare = realm();
  named(bare, ["__commaAgentHost", "__commaMeeting", "__commaElementInspector", "comma.agentHost", "comma.meeting", "comma.inspect"]);
  for (const [k, s] of Object.entries(allScripts)) {
    assert.doesNotThrow(() => bare.run(s), "bare " + k);
  }
  assert.deepEqual(bare.said, []);

  // Case 3: hostile host-key shapes (throwing getters, throwing functions, elements, revoked proxies, throwing Symbol.for):
  // removing try/catch from any production .pion isolated_script wrapper immediately fails this test.
  const hostileShapes = {
    "throwing getter": (key) => `Object.defineProperty(window,Symbol.for("${key}"),{configurable:true,get(){throw new Error("trap")}})`,
    "throwing method getter": (key, fn) => `Object.defineProperty(window,Symbol.for("${key}"),{configurable:true,value:{get ${fn}(){throw new Error("trap")}}})`,
    "method throws arguments": (key, fn) => `Object.defineProperty(window,Symbol.for("${key}"),{configurable:true,value:{${fn}(){throw new Error(Array.prototype.join.call(arguments,","))}}})`,
    "element object": (key, fn) => `Object.defineProperty(window,Symbol.for("${key}"),{configurable:true,value:{nodeType:1,${fn}:{nodeType:1}}})`,
    "revoked proxy": (key) => `{const p=Proxy.revocable({},{});p.revoke();Object.defineProperty(window,Symbol.for("${key}"),{configurable:true,value:p.proxy})}`,
    "throwing Symbol.for": () => `Symbol.for=function(){throw new Error("no registry")}`,
  };
  const targets = {
    agent_abort: ["comma.agentHost", "run"],
    agent_fill: ["comma.agentHost", "run"],
    meeting_ask: ["comma.meeting", "ask"],
    inspector_start: ["comma.inspect", "start"],
    inspector_cancel: ["comma.inspect", "cancel"],
    inspector_highlight: ["comma.inspect", "highlight"],
    inspector_rect: ["comma.inspect", "rect"],
  };
  const hasSecret = (w) => [AGENT, MEET, PICK, SECRET].some((x) => String(w).includes(x));
  for (const [shape, plant] of Object.entries(hostileShapes)) {
    for (const [k, [key, fn]] of Object.entries(targets)) {
      const r = realm();
      r.run(plant(key, fn));
      assert.doesNotThrow(() => r.run(allScripts[k]), `${shape} / ${k}`);
      assert.equal(r.said.filter(hasSecret).length, 0, `${shape} / ${k} secret leak`);
    }
  }
});

test("P2-1 / F-A (page world): page preload installs although HTML elements are named __commaPreloaded or comma.pagePreloaded", () => {
  const page = realm();
  named(page, ["__commaPreloaded", "comma.pagePreloaded"]);
  page.preload(tabPagePreload());
  assert.equal(page.run("typeof window.invarHost"), "undefined");
  assert.deepEqual(page.listeners.filter((l) => l === "click" || l === "auxclick"), ["click", "auxclick"], "app-links listeners attached");
  assert.equal(page.run("typeof window.__commaPasskeys"), "object", "passkey guard installed");
});

// Pre-planted Symbol mark or tampered Symbol.for before AtDocumentStart in page world:
// every shape must leave zero bridge on window, hand none to attacker functions, and say nothing privileged.
const planted = {
  "non-configurable undefined value": 'Object.defineProperty(window,Symbol.for("comma.pagePreloaded"),{value:undefined})',
  "non-configurable accessor with a setter": 'Object.defineProperty(window,Symbol.for("comma.pagePreloaded"),{get(){return undefined},set(v){window.kept=v}})',
  "accessor that throws": 'Object.defineProperty(window,Symbol.for("comma.pagePreloaded"),{get(){throw new Error("trap")}})',
  "a function that reads its caller and arguments": 'Object.defineProperty(window,Symbol.for("comma.pagePreloaded"),{value:function(){window.kept=arguments.length?arguments[0]:undefined;try{window.keptCaller=arguments.callee.caller}catch(e){}}})',
  "a non-function": 'Object.defineProperty(window,Symbol.for("comma.pagePreloaded"),{value:1})',
  "defineProperty that swallows and keeps what it is given": 'const own=Object.defineProperty,mk=Symbol.for("comma.pagePreloaded");Object.defineProperty=function(t,k,d){if(k===mk){window.keptAgain=d&&d.value;return t}return own(t,k,d)}',
  "defineProperty that throws for the mark": 'const own=Object.defineProperty,mk=Symbol.for("comma.pagePreloaded");Object.defineProperty=function(t,k,d){if(k===mk)throw new Error("no");return own(t,k,d)}',
  "Symbol.for tampered to return a string": 'Symbol.for=()=>"not-a-symbol";',
  "Symbol.for tampered to throw": 'Symbol.for=()=>{throw new Error("sym")};',
};
for (const [name, plant] of Object.entries(planted)) {
  test(`page once-guard planted before document start: ${name}`, () => {
    const page = realm();
    page.run(plant);
    try {
      page.preload(tabPagePreload());
    } catch {}
    assert.equal(page.run("typeof window.invarHost + typeof window.mbuiHost"), "undefinedundefined", "no bridge left in the window");
    assert.equal(page.run("typeof window.kept"), "undefined", "no bridge handed to page function");
    assert.ok(page.run("window.keptCaller === undefined || window.keptCaller === null"), "no caller read (strict: null)");
    assert.equal(page.said.filter((w) => w.includes(AGENT) || w.includes(MEET)).length, 0);
  });
}

test("calling the page once-mark function again re-attaches only App-link listeners", () => {
  const page = realm();
  page.preload(tabPagePreload());
  const before = page.listeners.length;
  const saidBefore = page.said.length;
  const out = page.run('const r=window[Symbol.for("comma.pagePreloaded")]();typeof r');
  assert.equal(out, "undefined");
  assert.deepEqual(page.listeners.slice(before), ["click", "auxclick"]);
  assert.equal(page.said.length, saidBefore);
});

test("N3 full intrinsic tampering in isolated realm does not hijack agent dispatch", () => {
  const iso = realm();
  iso.preload(tabIsolatedPreload());
  iso.said.length = 0;
  iso.run(`Reflect.apply=()=>{throw new Error("apply")};Function.prototype.call=()=>{throw new Error("call")};Function.prototype.apply=()=>{throw new Error("fapply")};
    Object.prototype.hasOwnProperty=()=>true;Promise.prototype.then=()=>{throw new Error("then")};JSON.stringify=()=>"{}";`);
  iso.run(`window[Symbol.for("comma.agentHost")].run("${AGENT}",9,"abort",{"req":0})`);
  iso.run(`window[Symbol.for("comma.agentHost")].run("${AGENT}",10,"constructor",{})`);
  iso.run(`window[Symbol.for("comma.agentHost")].run("${AGENT}",11,"__proto__",{})`);
  const got = iso.said.map((w) => JSON.parse(w));
  assert.deepEqual(
    got.map((w) => [w.req, w.result]),
    [
      [9, true],
      [10, { error: "invalid_input" }],
      [11, { error: "invalid_input" }],
    ],
  );
});

test("wrong or missing nonces reach nothing and say nothing", () => {
  const iso = realm();
  iso.preload(tabIsolatedPreload());
  iso.said.length = 0;
  for (const n of ['""', "undefined", JSON.stringify(AGENT.toUpperCase()), JSON.stringify(AGENT + "0"), "({toString(){return '" + AGENT + "'}})"]) {
    iso.run(`window[Symbol.for("comma.agentHost")].run(${n},1,"abort",{})`);
  }
  assert.equal(iso.said.length, 0);
});

test("a bridge given by the old name, or by both, is taken too", () => {
  for (const both of [false, true]) {
    const page = realm();
    page.preload((both ? "Object.defineProperty(window,'mbuiHost',{configurable:true,get(){return window.invarHost},set(v){window.invarHost=v}});" : "window.mbuiHost=window.invarHost;delete window.invarHost;") + tabPagePreload());
    assert.equal(page.run("typeof window.invarHost + typeof window.mbuiHost"), "undefinedundefined");
  }
});

test("a frame of the page's own site, or a popup, whose built-ins were changed before the preload is left no bridge, nor gives it to them", () => {
  for (const change of [
    "Function.prototype.bind=function(to){if(typeof to?.post==='function')window.kept=to;return ()=>{}};",
    "Function.prototype.bind=()=>{throw 1};Object.defineProperty=()=>{throw 1};",
    "window.URL=undefined;window.addEventListener=undefined;JSON.stringify=undefined;Reflect.apply=undefined;",
    'Object.defineProperty(window,Symbol.for("comma.pagePreloaded"),{get(){window.kept=window.invarHost;return undefined}});',
  ]) {
    const page = realm();
    for (const altered of [realm({ top: page.window }), realm()]) {
      altered.run(change);
      try {
        altered.preload(tabPagePreload());
      } catch {}
      assert.equal(altered.run("typeof window.invarHost + typeof window.mbuiHost + typeof window.kept"), "undefinedundefinedundefined", change);
      assert.equal(altered.said.concat(page.said).filter((w) => w.includes(AGENT)).length, 0);
    }
  }
});

test("what the app runs in isolated world reaches its own side by Symbol on `window`, non-configurable", () => {
  const iso = realm({ origin: "https://meet.google.com" });
  iso.keep();
  iso.preload(tabIsolatedPreload());
  for (const sym of ["comma.agentHost", "comma.meeting", "comma.inspect"]) {
    const own = iso.run(`window[Symbol.for("${sym}")]`);
    assert.equal(typeof own, "object", sym);
    iso.run(`{const k=Symbol.for("${sym}");globalThis={[k]:{run(...given){heard.push(given)}}};try{window[k]={}}catch{};try{delete window[k]}catch{};try{Object.defineProperty(window,k,{value:{}})}catch{}}`);
    assert.equal(iso.run(`window[Symbol.for("${sym}")]`), own, sym);
    iso.run("window.globalThis=window");
  }
});

test("a page that taps what every object has reads no nonce as the agent's page side speaks", () => {
  const said = [];
  const context = createContext({ say: (w) => said.push(w) });
  runInContext(`globalThis.speak=(${tell}\n)(say,JSON.stringify,"n","d")`, context);
  runInContext(
    `heard=[];for(const k of ["state","result","req","nonce","commaAgent"])Object.defineProperty(Object.prototype,k,{configurable:true,set(v){heard.push(this.nonce)},get(){heard.push("get")}});
     Object.prototype.toJSON=function(){if(this.nonce)heard.push(this.nonce);return this};`,
    context,
  );
  runInContext(`speak({state:"nav"});speak({req:1,result:{url:"u"}})`, context);
  assert.deepEqual(said.map((w) => JSON.parse(w)), [
    { commaAgent: 1, nonce: "n", doc: "d", state: "nav" },
    { commaAgent: 1, nonce: "n", doc: "d", req: 1, result: { url: "u" } },
  ]);
  assert.ok(!JSON.parse(runInContext("delete Object.prototype.toJSON;JSON.stringify(heard)", context)).includes("n"));
});

test("nor does it read the picker's nonce as a pick ends", () => {
  const iso = realm();
  iso.keep();
  iso.preload(tabIsolatedPreload());
  iso.run(`Object.prototype.toJSON=function(){if(this.nonce)heard.push(this.nonce);return this};${hostInspectStartScript("pick", 1)}`);
  iso.said.length = 0;
  iso.timers.at(-1)();
  iso.run("delete Object.prototype.toJSON");
  assert.deepEqual(iso.said.map((w) => JSON.parse(w)), [{ commaInspector: 1, nonce: "pick", gen: 1, status: "cancelled" }]);
  assert.deepEqual(iso.heard(), []);
});

test("the agent's page side speaks through the stringify kept from before the page's scripts, and throws nothing at the page", () => {
  const said = [];
  const context = createContext({ say: (w) => said.push(w) });
  runInContext(`globalThis.speak=(${tell}\n)(say,JSON.stringify,"n","d")`, context);
  runInContext("heard=[];JSON.stringify=(v)=>{heard.push(v.nonce);return ''}", context);
  runInContext(`speak({state:"nav"})`, context);
  assert.equal(runInContext("heard.length", context), 0);
  assert.deepEqual(said.map((w) => JSON.parse(w)), [{ commaAgent: 1, nonce: "n", doc: "d", state: "nav" }]);
  runInContext("const round={};round.round=round;speak({result:round})", context);
  assert.equal(said.length, 1);
});
