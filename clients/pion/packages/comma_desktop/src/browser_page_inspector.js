// The sidebar browser's element picker, run at the start of every document of a tab and of its frames before any
// script of the page's own, ahead of the WebAuthn guard (`NativeView::browser`'s `preload`, browser_inspect.pion's
// `browser_page_preload`): the Electron app's `element-inspector.ts`, its answers on Invar's bridge instead of a
// promise Main awaits.
//
// Only the top frame picks. It keeps the app's bridge (`invarHost.post`, bound to its host) before the page's scripts
// run; `keepBridge` false (no passkey broker on this platform) takes the bridge from every frame here, so the guard
// after it sees none. The app starts a pick with its own nonce and generation (`__commaElementInspector.start`), and
// every answer carries both back (`{"commaInspector":1}`): an answer to a pick the app did not start, or to one it has
// let go of, is not heard. The app takes the frame from the web view, never from these words; once it has it, it asks
// where the element is now (`rect`) and keeps no picture of an element that moved meanwhile. What the picker calls is
// taken as it installs, before any script of the page can stand in for it and read a nonce, and it hears only the
// person's own presses (`isTrusted`), on the window ahead of the page's listeners.
function installBrowserSidebarElementInspector(keepBridge) {
  const bridge = globalThis.invarHost || globalThis.mbuiHost;
  const topFrame = globalThis.top === globalThis.self;
  const say = topFrame && bridge && typeof bridge.post === "function" ? bridge.post.bind(bridge) : undefined;
  if (!keepBridge && bridge !== undefined) {
    try {
      delete globalThis.invarHost;
      delete globalThis.mbuiHost;
    } catch {}
  }
  if (!say) return;

  const stringify = JSON.stringify;
  const assign = Object.assign;
  const frame = globalThis.requestAnimationFrame.bind(globalThis);
  const later = globalThis.setTimeout.bind(globalThis);
  const unlater = globalThis.clearTimeout.bind(globalThis);
  const listen = globalThis.addEventListener.bind(globalThis);
  const maxTextLength = 3000;
  const maxHtmlLength = 6000;
  const allowedAttributes = new Set(["alt", "aria-label", "class", "href", "id", "name", "placeholder", "role", "src", "title", "type"]);
  let active = false;
  let hoveredElement;
  let selectedElement;
  // From the click until the app has grabbed the element: no outline is drawn, even when the page scrolls.
  let capturing = false;
  // The pick under way: its nonce and generation (undefined: none); the one whose element was told last, for `rect`.
  let pick;
  let told;
  let selectionTimeout;
  let host;
  let hoverBox;

  const post = (token, event) => {
    try {
      say(stringify(assign({ commaInspector: 1, nonce: token.nonce, gen: token.gen }, event)));
    } catch {}
  };
  // (made as the first pick starts: at document start there is no document element to hold it)
  const overlay = () => {
    if (host) return host;
    host = document.createElement("div");
    host.id = "comma-browser-sidebar-element-inspector";
    assign(host.style, { display: "none", inset: "0", pointerEvents: "none", position: "fixed", zIndex: "2147483647" });
    const shadow = host.attachShadow({ mode: "closed" });
    const style = document.createElement("style");
    style.textContent = `
      .comma-inspector-box {
        background: rgba(90, 111, 255, 0.22);
        border: 2px solid rgba(90, 111, 255, 0.9);
        border-radius: 4px;
        box-shadow: 0 0 0 1px rgba(255, 255, 255, 0.55);
        box-sizing: border-box;
        display: none;
        pointer-events: none;
        position: fixed;
      }
    `;
    hoverBox = document.createElement("div");
    hoverBox.className = "comma-inspector-box";
    shadow.append(style, hoverBox);
    document.documentElement.append(host);
    return host;
  };
  const clipped = (value, maxLength) => {
    const normalized = value.replace(/\s+/gu, " ").trim();
    return normalized.length <= maxLength ? normalized : `${normalized.slice(0, maxLength)}\n...[truncated]`;
  };
  const hideBox = () => {
    if (hoverBox) hoverBox.style.display = "none";
  };
  const showBox = (element) => {
    const rect = element.getBoundingClientRect();
    if (!hoverBox || rect.width <= 0 || rect.height <= 0) {
      hideBox();
      return;
    }
    assign(hoverBox.style, { display: "block", height: `${rect.height}px`, left: `${rect.left}px`, top: `${rect.top}px`, width: `${rect.width}px` });
  };
  const cssEscape = (value) => (globalThis.CSS?.escape ? globalThis.CSS.escape(value) : value.replace(/[^a-zA-Z0-9_-]/gu, "\\$&"));
  const selectorForElement = (element) => {
    if (element.id) return `#${cssEscape(element.id)}`;
    const parts = [];
    let current = element;
    while (current && current !== document.documentElement && parts.length < 6) {
      let part = current.tagName.toLowerCase();
      const classes = Array.from(current.classList).slice(0, 3);
      if (classes.length > 0) part += `.${classes.map(cssEscape).join(".")}`;
      const parent = current.parentElement;
      if (parent) {
        const siblings = Array.from(parent.children).filter((sibling) => sibling.tagName === current?.tagName);
        if (siblings.length > 1) part += `:nth-of-type(${siblings.indexOf(current) + 1})`;
      }
      parts.unshift(part);
      current = parent;
    }
    return parts.join(" > ") || element.tagName.toLowerCase();
  };
  const finish = (status) => {
    const token = pick;
    active = false;
    capturing = false;
    hoveredElement = undefined;
    selectedElement = undefined;
    if (host) host.style.display = "none";
    hideBox();
    pick = undefined;
    told = undefined;
    if (selectionTimeout !== undefined) {
      unlater(selectionTimeout);
      selectionTimeout = undefined;
    }
    if (token && status) post(token, { status });
  };
  const elementFromEvent = (event) => {
    const target = event.target;
    if (target instanceof Element) return target;
    if (target instanceof Node && target.parentElement) return target.parentElement;
    return undefined;
  };
  const visibleElementText = (element) => {
    if (element instanceof HTMLInputElement) return ["hidden", "password"].includes(element.type.toLowerCase()) ? "" : element.value;
    if (element instanceof HTMLTextAreaElement) return element.value;
    if (element instanceof HTMLSelectElement) return element.selectedOptions[0]?.textContent || element.value;
    if (element instanceof HTMLElement) return element.innerText || "";
    return element.textContent || "";
  };
  const blockedHtmlTags = new Set(["embed", "iframe", "noscript", "object", "script", "style", "template"]);
  const isSensitiveOrHiddenElement = (element) => {
    const tagName = element.tagName.toLowerCase();
    if (blockedHtmlTags.has(tagName)) return true;
    if (tagName === "input" && ["hidden", "password"].includes((element.getAttribute("type") || "text").toLowerCase())) return true;
    if (element.hasAttribute("hidden") || element.hasAttribute("inert") || element.getAttribute("aria-hidden")?.toLowerCase() === "true") return true;
    try {
      const computedStyle = globalThis.getComputedStyle(element);
      return computedStyle.display === "none" || computedStyle.opacity === "0" || computedStyle.visibility === "collapse" || computedStyle.visibility === "hidden";
    } catch {
      return true;
    }
  };
  const sanitizedElementHtml = (element) => {
    if (isSensitiveOrHiddenElement(element)) return "";
    const clone = element.cloneNode(true);
    if (!(clone instanceof Element)) return "";
    const sanitizeElement = (source, sanitized) => {
      for (const attribute of Array.from(sanitized.attributes)) {
        if (!allowedAttributes.has(attribute.name)) sanitized.removeAttribute(attribute.name);
      }
      if (sanitized.tagName.toLowerCase() === "textarea") sanitized.textContent = "";
      for (const child of Array.from(sanitized.childNodes)) {
        if (child.nodeType === Node.COMMENT_NODE) child.remove();
      }
      const sourceChildren = Array.from(source.children);
      const sanitizedChildren = Array.from(sanitized.children);
      for (const [index, sourceChild] of sourceChildren.entries()) {
        const sanitizedChild = sanitizedChildren[index];
        if (!sanitizedChild) continue;
        if (isSensitiveOrHiddenElement(sourceChild)) {
          sanitizedChild.remove();
          continue;
        }
        sanitizeElement(sourceChild, sanitizedChild);
      }
    };
    sanitizeElement(element, clone);
    return clipped(clone.outerHTML || "", maxHtmlLength);
  };
  const onMouseMove = (event) => {
    if (!active) return;
    hoveredElement = elementFromEvent(event);
    if (hoveredElement) showBox(hoveredElement);
  };
  // (while it picks, the person's presses are the picker's: the page hears none of them, nor a press it made itself)
  const swallow = (event) => {
    if (!active) return;
    event.preventDefault();
    event.stopImmediatePropagation();
    event.stopPropagation();
  };
  const onClick = (event) => {
    if (!active) return;
    if (!event.isTrusted) {
      swallow(event);
      return;
    }
    const element = elementFromEvent(event);
    if (!element) return;
    event.preventDefault();
    event.stopImmediatePropagation();
    event.stopPropagation();
    const rect = element.getBoundingClientRect();
    // (as name, value pairs: the app reads no object's keys)
    const attributes = [];
    for (const attribute of Array.from(element.attributes)) {
      if (allowedAttributes.has(attribute.name)) attributes.push([attribute.name, clipped(attribute.value, 500)]);
    }
    active = false;
    selectedElement = element;
    // The app grabs the element as the page shows it: the outline goes first, and the answer goes once a frame
    // without it has been painted. Until then the pick stays open: a cancel or the timeout still ends it.
    capturing = true;
    hideBox();
    const token = pick;
    const selection = {
      status: "selected",
      element: {
        attributes,
        outerHTML: sanitizedElementHtml(element),
        rect: { height: rect.height, width: rect.width, x: rect.x, y: rect.y },
        selector: selectorForElement(element),
        tagName: element.tagName.toLowerCase(),
        text: clipped(visibleElementText(element), maxTextLength),
      },
      inspectionId: globalThis.crypto?.randomUUID?.() ?? `inspection-${Date.now()}-${Math.random().toString(36).slice(2)}`,
      page: { title: document.title || "", url: globalThis.location.href },
      viewport: globalThis.innerWidth,
    };
    frame(() =>
      frame(() => {
        if (!token || pick !== token) return;
        pick = undefined;
        told = token;
        if (selectionTimeout !== undefined) {
          unlater(selectionTimeout);
          selectionTimeout = undefined;
        }
        post(token, selection);
      })
    );
  };
  const cancel = () => finish("cancelled");
  // (where the element told last is now, in the same CSS pixels, once the app has grabbed the page)
  const where = () => {
    const token = told;
    if (!token) return;
    const r = selectedElement && selectedElement.isConnected ? selectedElement.getBoundingClientRect() : undefined;
    post(token, { status: "rect", rect: r ? { height: r.height, width: r.width, x: r.x, y: r.y } : null, viewport: globalThis.innerWidth });
  };
  const highlight = () => {
    capturing = false;
    if (selectedElement) showBox(selectedElement);
  };
  const updateOverlay = () => {
    if (capturing) return;
    const element = selectedElement ?? (active ? hoveredElement : undefined);
    if (element) showBox(element);
  };
  // (a pick started again ends the one before it unsaid: the app let go of it as it started this one)
  const start = (nonce, gen) => {
    if (typeof nonce !== "string" || typeof gen !== "number") return;
    finish(undefined);
    overlay().style.display = "block";
    active = true;
    pick = { nonce, gen };
    selectionTimeout = later(cancel, 120000);
  };
  // (the app's own cancel: its outline gone, nothing said)
  const drop = () => finish(undefined);

  listen("mousemove", onMouseMove, true);
  listen("click", onClick, true);
  for (const kind of ["pointerdown", "mousedown", "pointerup", "mouseup", "auxclick", "dblclick", "contextmenu"]) listen(kind, swallow, true);
  listen(
    "keydown",
    (event) => {
      // Until the pick settles, including the frames it waits for after the click: the person's Escape is the
      // picker's, never the page's.
      if (pick && event.key === "Escape" && event.isTrusted) {
        event.preventDefault();
        event.stopImmediatePropagation();
        event.stopPropagation();
        cancel();
      }
    },
    true
  );
  listen("scroll", updateOverlay, true);
  listen("resize", updateOverlay);
  listen("pagehide", cancel);
  Object.defineProperty(globalThis, "__commaElementInspector", { value: Object.freeze({ start, cancel: drop, highlight, rect: where }) });
}
