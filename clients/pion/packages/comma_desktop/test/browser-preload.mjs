// The preloads a sidebar tab's web view runs (src/browser_inspect.pion's `browser_page_preload` for the page world and
// `browser_isolated_preload` for the `invar-app` isolated script world), made here of the same expressions the app
// makes them of, and VM realms to run them in.
import { readFileSync } from "node:fs";
import { createContext, runInContext } from "node:vm";

const read = (name) => readFileSync(new URL(`../src/${name}`, import.meta.url), "utf8");
export const AGENT = "00112233445566778899aabbccddeeff";
export const MEET = "ffeeddccbbaa99887766554433221100";

const made = (file, name, given) => {
  const body = read(file).match(new RegExp(`fn ${name}\\([^\\n]*\\) -> String \\{\\n([\\s\\S]*?)\\n\\}`))[1];
  const lines = body.split("\n").filter((line) => !/^\s*(\/\/|let )/.test(line));
  const words = lines.join("\n").trim().replace(/\(if (.+?) \{ (.+?) \} else \{ (.+?) \}\)/g, "($1 ? $2 : $3)");
  return new Function(...Object.keys(given), `return ${words}`)(...Object.values(given));
};

// Page-world preload (zero nonces, zero privileged channels): app-links + passkey guard only.
export const tabPagePreload = ({ platform = 0 } = {}) =>
  made("browser_inspect.pion", "browser_page_preload", {
    platform,
    browser_page_once_source: read("browser_page_once.js"),
    browser_app_links_preload: () =>
      made("browser_app_links.pion", "browser_app_links_preload", {
        platform,
        origins: '["https://app.comma.surf"]',
        browser_app_links_source: read("browser_page_app_links.js"),
      }),
    browser_passkey_preload: () =>
      made("passkey_host.pion", "browser_passkey_preload", {
        platform,
        browser_passkey_guard: read("browser_page_webauthn.js"),
        browser_passkey_bridged: (on) => on === 0,
      }),
  });

// Isolated-world (`invar-app`, main frame only) preload: agent + Google Meet presence + element inspector.
export const tabIsolatedPreload = ({ agent = AGENT, meeting = MEET } = {}) =>
  made("browser_inspect.pion", "browser_isolated_preload", {
    agent,
    meeting: meeting && `(${read("browser_page_meeting.js")}\n)("${meeting}",bridge);\n`,
    browser_agent_preload: (nonce) =>
      made("browser_agent.pion", "browser_agent_preload", {
        nonce,
        browser_agent_page_source: read("browser_agent_page.js"),
        browser_agent_cursor_source: read("browser_agent_cursor.js"),
        browser_agent_tell_source: read("browser_agent_tell.js"),
        browser_agent_host_source: read("browser_agent_host.js"),
      }),
    browser_inspector_source: read("browser_page_inspector.js"),
  });

// A document's window as it is before any script runs in it: `window`, `top` and `location` its own for good (HTML's
// `LegacyUnforgeable`), `self` and `globalThis` anyone's of the same site to write over. `top`: the page's it is a frame
// of, itself where none. The host's bridge is made again each time the preload runs, as WebKit does.
export function realm({ top, origin = "https://shop.example", href = `${origin}/abc-defg-hij`, sharedDocument } = {}) {
  const said = [];
  const listeners = [];
  const timers = [];
  const context = createContext({ said, listeners, timers, URL, crypto, sharedDocument });
  runInContext(
    `Object.defineProperty(globalThis,"window",{value:globalThis});
     Object.defineProperty(globalThis,"location",{value:{origin:${JSON.stringify(origin)},pathname:"/abc-defg-hij",href:${JSON.stringify(href)}}});
     globalThis.self=globalThis;
     globalThis.heard=[];
     globalThis.document=sharedDocument||{readyState:"complete",baseURI:location.href,addEventListener(){},documentElement:{append(){}},querySelectorAll:()=>[],createElement:()=>({style:{},append(){},attachShadow:()=>({append(){}})})};
     delete globalThis.sharedDocument;
     globalThis.addEventListener=(type)=>{listeners.push(type)};
     globalThis.requestAnimationFrame=globalThis.clearTimeout=()=>0;
     globalThis.setTimeout=(ends)=>{timers.push(ends);return 1};
     globalThis.performance={timeOrigin:1,now:()=>1,getEntriesByType:()=>[{type:"navigate"}]};
     globalThis.HTMLInputElement=class{get value(){return ""}set value(v){}};
     globalThis.HTMLTextAreaElement=class{get value(){return ""}set value(v){}};`,
    context,
  );
  context.outer = top;
  runInContext(`Object.defineProperty(globalThis,"top",{value:globalThis.outer||globalThis});delete globalThis.outer;`, context);
  const run = (code) => runInContext(code, context);
  return {
    context,
    said,
    listeners,
    timers,
    run,
    window: run("window"),
    // (what the page heard, by its own words)
    heard: () => JSON.parse(run("window.stringifyOwn(window.heard)")),
    preload: (code) => {
      run("window.invarHost={post:(words)=>{said.push(words)}}");
      run(code);
    },
    keep: () => run("window.stringifyOwn=JSON.stringify"),
  };
}
