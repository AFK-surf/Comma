// node --test clients/pion/packages/comma_desktop/test/browser-page-app-links.test.mjs
//
// What stops a Mini App's run address in the sidebar browser's pages (src/browser_page_app_links.js), run as its web
// view runs it: before the page's scripts, in a realm of its own with the host's `invarHost`.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { createContext, runInContext } from "node:vm";
import { realm, tabPagePreload } from "./browser-preload.mjs";

const source = readFileSync(new URL("../src/browser_page_app_links.js", import.meta.url), "utf8");
const origins = ["https://app-staging.comma.surf", "https://app.comma.surf"];
const app = "https://app.comma.surf/#/apps/ws_1/a_1/run";

function page({ at = "https://news.example/story", topFrame = true, inFrames = true, isMac = true, how = "navigate", hasNavigation = true } = {}) {
  const said = [];
  const opened = [];
  const heard = { window: {}, navigation: {} };
  const on = (map) => (type, handler) => (map[type] ??= []).push(handler);
  const open = (...args) => {
    opened.push(args[0]);
    return "a window";
  };
  function FakeElement() {}
  FakeElement.prototype.hasAttribute = function (name) {
    return Object.prototype.hasOwnProperty.call(this, "_attrs") && this._attrs.includes(name);
  };
  const realm = {
    URL,
    Element: FakeElement,
    invarHost: { post: (words) => said.push(JSON.parse(words)) },
    location: { href: at },
    document: { baseURI: at },
    addEventListener: on(heard.window),
    open,
    performance: { getEntriesByType: () => [{ type: how }] },
    ...(hasNavigation ? { navigation: { addEventListener: on(heard.navigation) } } : {}),
  };
  realm.window = realm;
  realm.self = realm;
  realm.top = topFrame ? realm : {};
  const context = createContext(realm);
  const hang = runInContext(`(${source})(${JSON.stringify(origins)}, ${inFrames}, invarHost, ${isMac})`, context);
  const send = (map, type, event) => {
    let prevented = event.defaultPrevented ?? false;
    const whole = Object.create(
      { type, button: 0, preventDefault: () => (prevented = true), ...event },
      { defaultPrevented: { get: () => prevented } }
    );
    for (const handler of map[type] ?? []) handler(whole);
    return prevented;
  };
  return {
    said,
    opened,
    heard,
    context,
    hang,
    open: (...args) => runInContext("globalThis", context).open(...args),
    click: (href, { target = "", type = "click", download, attrs = [], ...event } = {}) => {
      const anchor = Object.assign(Object.create(FakeElement.prototype), { localName: "a", href, target, _attrs: attrs });
      if (download !== undefined) anchor.download = download;
      return send(heard.window, type, {
        composedPath: () => [{ localName: "span" }, anchor, { localName: "body" }],
        ...event,
      });
    },
    move: (url, { navigationType = "push", sameDocument = false, cancelable = true } = {}) =>
      send(heard.navigation, "navigate", { cancelable, navigationType, destination: { url, sameDocument } }),
  };
}

test("a link to an App is stopped and told, on any of Comma's origins and this machine; every other link is the page's", () => {
  for (const url of [app, "https://app-staging.comma.surf/#/apps/ws_1/a_1/run", "http://localhost/#/apps/ws_1/a_1/run"]) {
    const p = page();
    assert.equal(p.click(url), true, url);
    assert.deepEqual(p.said, [{ commaAppLink: 1, url, landed: false }]);
  }
  for (const url of [
    "https://app.comma.surf/",
    "https://app.comma.surf/#/tasks",
    "https://app.comma.surf/x#/apps/ws_1/a_1/run",
    "https://app.comma.surf.evil.example/#/apps/ws_1/a_1/run",
    "https://user@app.comma.surf/#/apps/ws_1/a_1/run",
    "https://news.example/#/apps/ws_1/a_1/run",
    "mailto:lin@example.com",
  ]) {
    const p = page();
    assert.equal(p.click(url), false, url);
    assert.deepEqual(p.said, []);
  }
});

test("an address with ids that do not hold is Comma's too, told as it is; its query is kept", () => {
  const p = page();
  assert.equal(p.click("https://app.comma.surf/#/apps/a_1/run"), true);
  assert.equal(p.click(`${app}?version=2`), true);
  assert.deepEqual(p.said.map((word) => word.url), ["https://app.comma.surf/#/apps/a_1/run", `${app}?version=2`]);
});

test("a click the page took is the page's; a new tab's, a middle click's are told", () => {
  const p = page();
  p.click(app, { defaultPrevented: true });
  p.click(app, { type: "auxclick", button: 2 });
  assert.deepEqual(p.said, []);
  assert.equal(p.click(app, { target: "_blank" }), true);
  assert.equal(p.click(app, { type: "auxclick", button: 1 }), true);
  assert.equal(p.said.length, 2);
});

test("a window opened on an App is told and none given; any other opens as before", () => {
  const p = page();
  assert.equal(p.open(app, "_blank"), null);
  assert.deepEqual(p.opened, []);
  assert.equal(p.said.length, 1);
  assert.equal(p.open("https://accounts.example/sign-in"), "a window");
  assert.equal(p.open(), "a window");
  assert.deepEqual(p.opened, ["https://accounts.example/sign-in", undefined]);
  assert.equal(p.said.length, 1);
});

test("a script's move to an App is stopped; a move within the document, back or again is not", () => {
  const p = page();
  assert.equal(p.move(app), true);
  assert.equal(p.move(app, { navigationType: "replace" }), true);
  assert.equal(p.said.length, 2);
  for (const other of [{ sameDocument: true }, { navigationType: "traverse" }, { navigationType: "reload" }, { cancelable: false }]) {
    assert.equal(p.move(app, other), false);
  }
  assert.equal(p.move("https://news.example/next"), false);
  assert.equal(p.said.length, 2);
});

test("Comma's own page in the tab moves within itself freely, and opens an App in a new tab as a link does", () => {
  const p = page({ at: "https://app.comma.surf/#/apps" });
  assert.equal(p.click(app), false);
  assert.deepEqual(p.said, []);
  assert.equal(p.click(app, { target: "_blank" }), true);
});

test("a document that starts at an App by a redirect is told as landed; one gone back to or loaded again is not", () => {
  assert.deepEqual(page({ at: app, hasNavigation: false }).said, [{ commaAppLink: 1, url: app, landed: true }]);
  assert.deepEqual(page({ at: app, how: "back_forward" }).said, []);
  assert.deepEqual(page({ at: app, how: "reload" }).said, []);
  assert.deepEqual(page({ at: app, topFrame: false }).said, []);
});

test("a frame's links are stopped only where the host hears frames", () => {
  assert.equal(page({ topFrame: false }).click(app), true);
  const unheard = page({ topFrame: false, inFrames: false });
  assert.equal(unheard.click(app), false);
  assert.equal(unheard.open(app), "a window");
});

// (the page's changes: what the part calls each time it is hung again, and as it tells an address)
test("hung again in a document written anew, it calls what was there at first, and gives the page's nothing", () => {
  const p = page();
  runInContext(
    `taken=[];
     Function.prototype.bind=function(self){taken.push(typeof self?.post);return ()=>{}};
     addEventListener=()=>taken.push("listener");
     Reflect.apply=(f,self,args)=>{taken.push("apply")};
     Object.prototype.toJSON=function(){taken.push("told");return {}};`,
    p.context
  );
  for (const map of [p.heard.window, p.heard.navigation]) for (const type of Object.keys(map)) delete map[type];
  p.hang();
  assert.deepEqual(Object.keys(p.heard.window), ["click", "auxclick"]);
  assert.equal(p.click(app), true);
  assert.equal(p.move(app), true);
  assert.deepEqual(p.said, [app, app].map((url) => ({ commaAppLink: 1, url, landed: false })));
  assert.equal(runInContext("taken.length", p.context), 0);
});

test("cmd_click / ctrl_click / middle_click on web links opens background commaBrowserTab while preserving OAuth popups & guards", () => {
  const docUrl = "https://docs.example/guide";
  const mac = page({ isMac: true });
  assert.equal(mac.click(docUrl, { metaKey: true }), true);
  assert.equal(mac.click(docUrl, { metaKey: true, target: "_blank" }), true);
  assert.equal(mac.click(docUrl, { type: "auxclick", button: 1 }), true);
  assert.deepEqual(mac.said, [
    { commaBrowserTab: 1, url: docUrl },
    { commaBrowserTab: 1, url: docUrl },
    { commaBrowserTab: 1, url: docUrl },
  ]);

  // Windows/Linux uses ctrlKey, not metaKey; macOS rejects ctrlKey.
  assert.equal(mac.click(docUrl, { ctrlKey: true }), false);
  const win = page({ isMac: false });
  assert.equal(win.click(docUrl, { metaKey: true }), false);
  assert.equal(win.click(docUrl, { ctrlKey: true }), true);
  assert.deepEqual(win.said, [{ commaBrowserTab: 1, url: docUrl }]);

  // Guard rails: defaultPrevented, untrusted synthetic click, download attribute, non-http(s), credentials, plain target="_blank", window.open.
  const g = page({ isMac: true });
  assert.equal(g.click(docUrl, { metaKey: true, defaultPrevented: true }), true);
  assert.equal(g.click(docUrl, { metaKey: true, isTrusted: false }), false);
  assert.equal(g.click(docUrl, { metaKey: true, attrs: ["download"] }), false);
  assert.equal(g.click(docUrl, { metaKey: true, download: "report.pdf" }), false);
  assert.equal(g.click("mailto:lin@example.com", { metaKey: true }), false);
  assert.equal(g.click("javascript:alert(1)", { metaKey: true }), false);
  assert.equal(g.click("https://user:pass@docs.example/secret", { metaKey: true }), false);
  assert.equal(g.click(docUrl, { target: "_blank" }), false);
  assert.equal(g.open("https://accounts.example/oauth", "_blank"), "a window");
  assert.deepEqual(g.said, []);

  // Re-hanging after document.open() and prototype tampering still uses captured primitives safely.
  runInContext(`Element.prototype.hasAttribute = () => { throw new Error("tampered"); };`, g.context);
  for (const type of Object.keys(g.heard.window)) delete g.heard.window[type];
  g.hang();
  assert.equal(g.click(docUrl, { metaKey: true, attrs: ["download"] }), false);
  assert.equal(g.click(docUrl, { metaKey: true }), true);
  assert.deepEqual(g.said, [{ commaBrowserTab: 1, url: docUrl }]);
});

test("tabPagePreload builds browser_app_links_preload across platforms and wires platform modifier keys", () => {
  for (const [platform, metaOpens, ctrlOpens] of [
    [0, true, false],
    [1, false, true],
  ]) {
    const r = realm();
    r.run("window.clickHandlers=[];const orig=window.addEventListener;window.addEventListener=(t,fn)=>{orig(t,fn);if(t==='click')window.clickHandlers.push(fn)};");
    r.preload(tabPagePreload({ platform }));
    r.said.length = 0;
    const trigger = (mods) =>
      r.run(
        `(() => {
          let prevented = false;
          const ev = {
            type: "click",
            button: 0,
            isTrusted: true,
            defaultPrevented: false,
            metaKey: ${Boolean(mods.metaKey)},
            ctrlKey: ${Boolean(mods.ctrlKey)},
            shiftKey: false,
            altKey: false,
            preventDefault() { prevented = true; this.defaultPrevented = true; },
            composedPath: () => [{ localName: "a", href: "https://docs.example/preload", target: "" }],
          };
          for (const fn of window.clickHandlers) fn(ev);
          return prevented;
        })()`,
      );
    assert.equal(trigger({ metaKey: true }), metaOpens, `platform ${platform} metaKey`);
    assert.equal(trigger({ ctrlKey: true }), ctrlOpens, `platform ${platform} ctrlKey`);
    assert.deepEqual(
      r.said.map((w) => JSON.parse(w)),
      [{ commaBrowserTab: 1, url: "https://docs.example/preload" }],
    );
  }
});
