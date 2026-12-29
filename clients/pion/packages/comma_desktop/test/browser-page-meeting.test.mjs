// node --test clients/pion/packages/comma_desktop/test/browser-page-meeting.test.mjs
//
// Whether a Google Meet page is in a call (src/browser_page_meeting.js), run as its web view runs it: before the page's
// scripts, in a realm of its own with the host's `invarHost`.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { createContext, runInContext } from "node:vm";

const source = readFileSync(new URL("../src/browser_page_meeting.js", import.meta.url), "utf8");
const nonce = "0123456789abcdef";

// (a button of the page: its icons' words, whether it is laid out, how it is seen)
const button = (icons, { laidOut = true, visibility = "visible" } = {}) => ({
  visibility,
  getClientRects: () => (laidOut ? [{}] : []),
  querySelectorAll: () => icons.map((textContent) => ({ textContent })),
});
const lobby = [button(["mic"]), button(["videocam"]), button([]), button(["Join now"])];
const hangUp = button([" call_end "]);

function page({ origin = "https://meet.google.com", path = "/abc-defg-hij", topFrame = true, bridge = true, buttons = lobby, changed = "" } = {}) {
  const said = [];
  const listeners = {};
  const state = { buttons };
  const realm = {
    location: { origin, pathname: path },
    performance: { timeOrigin: 1 },
    document: { querySelectorAll: () => state.buttons },
    getComputedStyle: (b) => ({ visibility: b.visibility }),
    addEventListener: (type, handler) => (listeners[type] ??= []).push(handler),
    ...(bridge ? { invarHost: { post: (words) => said.push(words) } } : {}),
  };
  realm.window = realm;
  realm.self = realm;
  realm.top = topFrame ? realm : {};
  const context = createContext(realm);
  runInContext(changed, context);
  // (the bridge is out of the window by then: browser_page_once.js)
  runInContext(`{const bridge=window.invarHost;delete window.invarHost;(${source}\n)(${JSON.stringify(nonce)}, bridge)}`, context);
  return {
    said,
    state,
    realm,
    run: (code) => runInContext(code, context),
    has: () => runInContext('Symbol.for("comma.meeting") in window', context),
    // (what the app runs in the page, and the page's answer)
    ask(req, under = nonce) {
      const before = said.length;
      runInContext(`(()=>{try{const h=window[Symbol.for("comma.meeting")],f=h&&h.ask;if(typeof f==="function"){const a=[${JSON.stringify(under)},${req}];f(a[0],a[1]);}}catch(_){}})();`, context);
      return said.slice(before).map((words) => JSON.parse(words));
    },
    shown: (persisted) => listeners.pageshow?.forEach((handler) => handler({ persisted })),
  };
}

test("a Meet document says that it is there, and answers in a call only while a hang-up button is seen", () => {
  const p = page();
  const [here] = p.said.map((words) => JSON.parse(words));
  assert.deepEqual({ ...here, doc: typeof here.doc }, { commaMeeting: 1, nonce, doc: "string", here: true });
  const answer = { commaMeeting: 1, nonce, doc: here.doc, at: "https://meet.google.com/abc-defg-hij" };
  assert.deepEqual(p.ask(1), [{ ...answer, req: 1, joined: false }], "the lobby");
  p.state.buttons = [...lobby, hangUp];
  assert.deepEqual(p.ask(2), [{ ...answer, req: 2, joined: true }], "in the call, muted or not");
  p.state.buttons = [button(["call_end"], { laidOut: false }), button(["call_end"], { visibility: "hidden" }), button(["call_end_alt"])];
  assert.deepEqual(p.ask(3), [{ ...answer, req: 3, joined: false }], "a button not seen, or another's icon");
  p.state.buttons = [{ getClientRects: () => { throw new Error("gone"); } }];
  assert.deepEqual(p.ask(4), [{ ...answer, req: 4, joined: false }], "what cannot be read is not a call");
});

test("the words the host looks for come first, as it matches them", () => {
  const p = page();
  p.ask(1);
  assert.equal(p.said.length, 2);
  for (const words of p.said) assert.ok(words.startsWith('{"commaMeeting":1,'));
});

test("a page not of Meet's and a view with no bridge get an inert stub; a frame gets nothing", () => {
  for (const p of [page({ origin: "https://meet.google.com.example" }), page({ origin: "http://meet.google.com" }), page({ origin: "https://news.example" }), page({ bridge: false })]) {
    assert.equal(p.has(), true, "inert Symbol.for('comma.meeting') stub installed on every top-level page (P1-1/N4)");
    assert.deepEqual(p.said, []);
    assert.deepEqual(p.ask(1), []);
    assert.equal(p.run('String(window[Symbol.for("comma.meeting")].ask)').includes(nonce), false);
  }
  const frame = page({ topFrame: false });
  assert.equal(frame.has(), false);
  assert.deepEqual(frame.said, []);
});

test("a frame of Meet's own site that its page has take itself for the main one gets nothing", () => {
  const listens = "heard=[];JSON.stringify=(v)=>{heard.push(String(v));return ''};";
  for (const changed of ["self=top;", "globalThis=top;", "globalThis={top:1,self:1,invarHost:window.invarHost,addEventListener(){}};"]) {
    const p = page({ topFrame: false, changed: listens + changed });
    assert.deepEqual(p.said, []);
    assert.equal(p.run('typeof window[Symbol.for("comma.meeting")] + heard.length'), "undefined0", changed);
  }
});

test("the page's own scripts cannot ask, put another in its place, or read the nonce", () => {
  const p = page({ buttons: [hangUp] });
  assert.deepEqual(p.ask(1, "guess"), []);
  p.run('const k=Symbol.for("comma.meeting"); try { window[k] = { ask() {} } } catch {} try { window[k].ask = () => {} } catch {} try { delete window[k]; } catch {}');
  p.run("Object.prototype.toJSON = function () { globalThis.seen = this; return {}; }; window.invarHost = { post() { globalThis.taken = true; } };");
  assert.equal(p.ask(2)[0].joined, true);
  assert.equal(p.realm.seen, undefined);
  assert.equal(p.realm.taken, undefined);
  assert.equal(p.run('String(window[Symbol.for("comma.meeting")].ask) + JSON.stringify(Object.keys(globalThis))').includes(nonce), false);
});

test("a document gone back to says so again, under another name; one first shown does not", () => {
  const p = page();
  p.shown(false);
  assert.equal(p.said.length, 1);
  p.shown(true);
  const [first, again] = p.said.map((words) => JSON.parse(words));
  assert.equal(again.here, true);
  assert.notEqual(again.doc, first.doc);
  assert.equal(p.ask(1)[0].doc, again.doc);
});
