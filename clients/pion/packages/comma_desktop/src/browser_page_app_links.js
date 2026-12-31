// A Mini App's run address opened from the sidebar browser's pages, run at the start of every document of a tab and of
// its frames, before any script of the page's own (`NativeView::browser`'s `preload`, browser_inspect.pion's
// `browser_page_preload`): what the Electron app's `handleAppLink` stops in Main
// (browser-sidebar/index.ts), a page's web view having no such hook of its own. Such an address is not gone to; the app
// is told it (`{"commaAppLink":1}`) and opens the app (browser_app_links.pion, which reads it again).
//
// `origins`: Comma's own (config's `parseMiniAppRunLink`; this machine's always are). `inFrames` false: this host hears
// no frame, whose links are let be. A link followed, a window opened and, where the web view has the Navigation API, a
// script's or a form's move are stopped before any request. What comes in another way (a redirect, a script's move where
// there is no such API) is told once its document starts (`landed`).
//
// `bridge`: the app's (browser_page_once.js). Answers what hangs its listeners, which a document written anew
// (`document.open()`) has lost: hung twice, each is there once. What it calls then is what was there at first.
// `isMac`: true on macOS (`metaKey` opens a background sidebar browser tab), false elsewhere (`ctrlKey`).
function installBrowserSidebarAppLinks(origins, inFrames, bridge, isMac) {
  const topFrame = top === window;
  if (!bridge || typeof bridge.post !== "function" || !(topFrame || inFrames)) return;

  // (never given to a call a page may have put another in the place of: `bind` among them)
  const say = (words) => {
    bridge.post(words);
  };
  const stringify = JSON.stringify;
  const apply = Reflect.apply;
  const addListener = window.addEventListener;
  const listen = (type, heard) => apply(addListener, window, [type, heard]);
  const Address = window.URL;
  const hasAttr = window.Element && window.Element.prototype && window.Element.prototype.hasAttribute;
  const downloadGetter =
    window.HTMLAnchorElement && window.HTMLAnchorElement.prototype
      ? Object.getOwnPropertyDescriptor(window.HTMLAnchorElement.prototype, "download")?.get
      : undefined;
  const local = ["localhost", "127.0.0.1", "[::1]"];

  const hasDownload = (link) => {
    try {
      if (typeof hasAttr === "function" && apply(hasAttr, link, ["download"])) return true;
    } catch {}
    try {
      if (typeof downloadGetter === "function" && apply(downloadGetter, link, [])) return true;
    } catch {}
    return typeof link.download === "string" && link.download !== "";
  };

  // The run address `value` names from this document, as `parseMiniAppRunLink` takes it; undefined for any other.
  const runLink = (value) => {
    try {
      const url = new Address(value, document.baseURI);
      if ((url.protocol !== "http:" && url.protocol !== "https:") || url.username || url.password) return undefined;
      if (!local.includes(url.hostname) && !origins.includes(url.origin)) return undefined;
      if (url.pathname !== "/" || !url.hash.startsWith("#/apps/")) return undefined;
      const route = new Address(url.hash.slice(1), "https://route.invalid");
      if (!route.pathname.startsWith("/apps/") || !/\/run\/?$/.test(route.pathname)) return undefined;
      return `${url.origin}/#${route.pathname}${route.search}`;
    } catch {
      return undefined;
    }
  };
  const webLink = (value) => {
    try {
      const url = new Address(value, document.baseURI);
      if ((url.protocol !== "http:" && url.protocol !== "https:") || url.username || url.password) return undefined;
      return url.href;
    } catch {
      return undefined;
    }
  };
  const tell = (url, landed) => {
    try {
      say(stringify({ __proto__: null, commaAppLink: 1, url, landed }));
    } catch {}
  };
  const tellTab = (url) => {
    try {
      say(stringify({ __proto__: null, commaBrowserTab: 1, url }));
    } catch {}
  };
  // (a move within this document is its own, never a navigation)
  const within = (value) => {
    try {
      return new Address(value, document.baseURI).href.split("#")[0] === window.location.href.split("#")[0];
    } catch {
      return false;
    }
  };

  // (after the page's own handlers: a link they took is theirs)
  const followed = (event) => {
    if (event.defaultPrevented || (event.type === "auxclick" && event.button !== 1)) return;
    const link = event.composedPath().find((node) => node.localName === "a" && typeof node.href === "string" && node.href);
    if (!link) return;
    const url = runLink(link.href);
    const away =
      event.button === 1 || event.metaKey || event.ctrlKey || event.shiftKey ||
      (link.target && link.target !== "_self");
    if (url && (away || !within(link.href))) {
      event.preventDefault();
      tell(url, false);
      return;
    }
    if (event.isTrusted === false || hasDownload(link)) return;
    const primaryMod = isMac
      ? Boolean(event.metaKey && !event.ctrlKey && !event.altKey && !event.shiftKey)
      : Boolean(event.ctrlKey && !event.metaKey && !event.altKey && !event.shiftKey);
    const wantsTab =
      (event.type === "click" && event.button === 0 && primaryMod) ||
      (event.type === "auxclick" && event.button === 1 && !event.altKey && !event.shiftKey);
    if (!wantsTab) return;
    const tabUrl = webLink(link.href);
    if (!tabUrl) return;
    event.preventDefault();
    tellTab(tabUrl);
  };
  const open = window.open;
  if (typeof open === "function") {
    window.open = new Proxy(open, {
      apply(target, self, args) {
        const url = args.length > 0 ? runLink(args[0]) : undefined;
        if (!url) return Reflect.apply(target, self, args);
        tell(url, false);
        return null;
      },
    });
  }

  const moved = (event) => {
    if (!event.cancelable || event.destination.sameDocument) return;
    if (event.navigationType !== "push" && event.navigationType !== "replace") return;
    const url = runLink(event.destination.url);
    if (!url) return;
    event.preventDefault();
    tell(url, false);
  };
  const navigation = window.navigation;
  const addMove = navigation?.addEventListener;
  const hang = () => {
    listen("click", followed);
    listen("auxclick", followed);
    if (addMove) apply(addMove, navigation, ["navigate", moved]);
  };
  hang();

  // (one gone back to or loaded again stays the page it is)
  if (topFrame) {
    const url = runLink(window.location.href);
    const how = window.performance?.getEntriesByType?.("navigation")[0]?.type;
    if (url && (how === undefined || how === "navigate")) tell(url, true);
  }
  return hang;
}
