// node --test clients/pion/packages/comma_desktop/test/browser-agent-frame.test.mjs
//
// The agent's part of the sidebar browser's isolated preload (src/browser_agent.pion's `browser_agent_preload`) runs in
// the main frame's `invar-app` world. Even if a subframe realm is tampered with before script execution, it says
// nothing there, its nonce least of all; and runtime `Object.prototype.hasOwnProperty` / `Function.prototype.call`
// tampering cannot hijack `browser_agent_host.js` (N3).
import assert from "node:assert/strict";
import { test } from "node:test";
import { AGENT as NONCE, realm, tabIsolatedPreload, tabPagePreload } from "./browser-preload.mjs";

const isoPreload = tabIsolatedPreload({ meeting: "" });

test("the tab's isolated world says its start and ready under the nonce, while the page world holds no nonce", () => {
  const pagePreload = tabPagePreload();
  assert.equal(pagePreload.includes(NONCE), false);
  assert.equal(pagePreload.includes("comma.agentHost"), false);
  const iso = realm();
  iso.preload(isoPreload);
  assert.deepEqual(iso.said.map((words) => JSON.parse(words)).filter((word) => word.commaAgent).map((word) => [word.nonce, word.state]), [
    [NONCE, "start"],
    [NONCE, "ready"],
  ]);
});

const ways = {
  "as it is": "",
  "`self` its page's": "self=top;",
  "`globalThis` its page's": "globalThis=top;",
  "another `globalThis`": "{const w=globalThis;globalThis=new Proxy(w,{get:(t,k)=>k==='top'||k==='self'?w:Reflect.get(t,k)})}",
  both: "self=top;{const w=globalThis;globalThis=new Proxy(w,{get:(t,k)=>k==='top'||k==='self'?w:Reflect.get(t,k)})}",
  "`top` and `window` too, where it could": "for(const k of ['top','window'])try{Object.defineProperty(globalThis,k,{value:self})}catch{};self=top;",
};

for (const [name, change] of Object.entries(ways)) {
  test(`a frame its page changed says nothing of the agent's: ${name}`, () => {
    const page = realm();
    const frame = realm({ top: page.window });
    const listens = "JSON.stringify=((own)=>(v)=>{const s=own(v);heard.push(s);return s})(JSON.stringify);";
    frame.keep();
    frame.run(listens + change);
    frame.preload(isoPreload);
    assert.deepEqual([frame.said, page.said], [[], []]);
    assert.equal(frame.heard().filter((words) => words.includes(NONCE)).length, 0);
    assert.equal(frame.run('typeof window[Symbol.for("comma.agentHost")]'), "undefined");
  });
}

// (a function a frame's page put in a built-in's place can ask who called it, and read that one's words and what it was
// given, unless the caller is strict: the whole isolated preload is wrapped in a strict IIFE, even inside Windows' if block)
test("a frame's page reads none of the isolated preload through what it calls, including inside Windows' if-block wrapper", () => {
  for (const wrapped of [isoPreload, `if(window===top){\n${isoPreload}\n}`]) {
    const page = realm();
    const frame = realm({ top: page.window });
    frame.keep();
    frame.run(
      `Object.defineProperty=function(){
         for(let f=arguments.callee.caller,n=0;f&&n<8;f=f.caller,n++){heard.push(String(f));for(const a of f.arguments||[])heard.push(String(a))}
       };`,
    );
    frame.preload(wrapped);
    assert.equal(frame.heard().filter((words) => words.includes(NONCE)).length, 0);
  }
});

// N3: browser_agent_host.js captures Reflect.apply and Object.prototype.hasOwnProperty at install time.
test("N3: tampering with Object.prototype.hasOwnProperty or Function.prototype.call after install does not affect agent dispatch", () => {
  const iso = realm();
  iso.keep();
  iso.preload(isoPreload);
  const before = iso.said.length;
  iso.run(`
    Object.prototype.hasOwnProperty = function () { heard.push("hasOwnProperty"); return false; };
    Function.prototype.call = function () { heard.push("call"); return undefined; };
    window[Symbol.for("comma.agentHost")].run(${JSON.stringify(NONCE)}, 42, "abort", { req: 0 });
    window[Symbol.for("comma.agentHost")].run(${JSON.stringify(NONCE)}, 43, "toString", {});
  `);
  const replies = iso.said.slice(before).map((w) => JSON.parse(w));
  assert.deepEqual(
    replies.map((r) => [r.req, r.result]),
    [
      [42, true],
      [43, { error: "invalid_input" }],
    ],
  );
  assert.deepEqual(iso.heard(), []);
});
