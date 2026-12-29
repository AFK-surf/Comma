// node --test clients/pion/packages/comma_desktop/test/browser-page-app-links.test.mjs
//
// What stops a Mini App's run address in the sidebar browser's pages (src/browser_page_app_links.js), run as its web
// view runs it: before the page's scripts, in a realm of its own with the host's `invarHost`.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { createContext, runInContext } from "node:vm";

const source = readFileSync(new URL("../src/browser_page_app_links.js", import.meta.url), "utf8");
const origins = ["https://app-staging.comma.surf", "https://app.comma.surf"];
const app = "https://app.comma.surf/#/apps/ws_1/a_1/run";

function page({ at = "https://news.example/story", topFrame = true, inFrames = true, how = "navigate", hasNavigation = true } = {}) {
  const said = [];
  const opened = [];
  const heard = { window: {}, navigation: {} };
  const on = (map) => (type, handler) => (map[type] ??= []).push(handler);
  const open = (...args) => {
    opened.push(args[0]);
    return "a window";
  };
  const realm = {
    URL,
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
  const hang = runInContext(`(${source})(${JSON.stringify(origins)}, ${inFrames}, invarHost)`, context);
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
    click: (href, { target = "", type = "click", ...event } = {}) =>
      send(heard.window, type, {
        composedPath: () => [{ localName: "span" }, { localName: "a", href, target }, { localName: "body" }],
        ...event,
      }),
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
