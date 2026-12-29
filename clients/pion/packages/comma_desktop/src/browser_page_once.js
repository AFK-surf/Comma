// The start of the sidebar browser's preload (browser_inspect.pion's `browser_page_preload`), in a tab's page, its frames
// and its popups: the app's bridge is taken from the window here, before anything else, and given to the preload's parts
// by hand. None of them looks for it itself.
//
// WebKit runs a page's preload again in the same window after `document.open()`, the page's changes in it still there:
// another `JSON.stringify`, `Function.prototype.bind` or `globalThis` among them. Then nothing is made or said again: the
// bridge is taken from the page once more, and what stops a Mini App's address (`links`, whose answer hangs its
// listeners, gone with the document before) is hung again. Whether it ran is asked of `window`, whose name no script can
// give to something else, by a property no script can change; that second run reads nothing else of the page's.
//
// A frame of the page's own site, and a popup's window, can be altered by the page before the first time too: no part
// gives the bridge to a call the page may have put there, and one that throws leaves none in the window.
function runBrowserPageOnce(links, rest) {
  const bridge = window.invarHost || window.mbuiHost;
  try {
    delete window.invarHost;
  } catch {}
  try {
    delete window.mbuiHost;
  } catch {}
  const mark = Symbol.for("comma.pagePreloaded");
  if (typeof mark !== "symbol") return;
  const before = window[mark];
  if (before !== undefined) {
    if (typeof before === "function") before();
    return;
  }
  let again = () => {};
  Object.defineProperty(window, mark, { value: () => again() });
  again = links(bridge) || again;
  rest(bridge);
}
