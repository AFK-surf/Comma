/* eslint-disable unicorn/require-post-message-target-origin -- Worker and MessagePort messages do not accept an origin. */
/// <reference lib="dom" />
import { cardEngine, type CardEngine, type CardOutgoing } from "./cards";
import { cardCss } from "./cardStyles";
import { cardTokenDefaults } from "./cardTokenDefaults";
import { dynamicUiLevel } from "./level";
import { viewDrawing } from "./viewDraw";
import type { ViewStatus, ViewTone } from "./viewTree";

/** Fixed package resources. Generated content enters only through the bound port. */
export const dynamicUiUrl = "comma-ui://runtime/";
export const dynamicUiCsp =
  "default-src 'none'; script-src 'unsafe-inline' https:; worker-src blob:; style-src 'unsafe-inline' https:; connect-src 'none'; img-src https:; font-src https:; media-src 'none'; object-src 'none'; frame-src 'none'; base-uri 'none'; form-action 'none'";

function workerBootstrap(resources: string[], data: unknown, state: unknown) {
  // Keep the loader private and remove every public entry point before any
  // dependency runs. Only the host-validated declarations may initiate imports.
  const loadDeclaredScripts = (
    globalThis as typeof globalThis & { importScripts(...urls: string[]): void }
  ).importScripts.bind(globalThis);
  for (const name of ["importScripts", "Worker", "SharedWorker", "BroadcastChannel"]) {
    let target: object | null = globalThis;
    while (target) {
      const descriptor = Object.getOwnPropertyDescriptor(target, name);
      if (descriptor?.configurable)
        Object.defineProperty(target, name, {
          value: undefined,
          writable: false,
          configurable: false,
        });
      target = Object.getPrototypeOf(target);
    }
    Object.defineProperty(globalThis, name, {
      value: undefined,
      writable: false,
      configurable: false,
    });
  }
  const post = globalThis.postMessage.bind(globalThis);
  // The Worker runs from here: the host times the script, not the browser
  // starting this thread.
  post({ type: "started" });
  const clone = globalThis.structuredClone.bind(globalThis);
  const measure = JSON.stringify;
  const encode = TextEncoder.prototype.encode.bind(new TextEncoder());
  // SDK calls made in one Worker task leave together when it ends, so one
  // render pass is one update however many elements it touches. A batch stays
  // within the host's budget of 500 changes and 32 KiB per message.
  let batch: unknown[] = [];
  let batchSize = 0;
  const flush = () => {
    if (batch.length === 1) post(batch[0]);
    else if (batch.length) post({ type: "batch", ops: batch });
    batch = [];
    batchSize = 0;
  };
  const send = (update: unknown) => {
    // Copy at call time, as an immediate postMessage did: the script can
    // reuse and change the same object before the batch leaves.
    const copy = clone(update);
    const size = encode(measure(copy)).length + 1;
    if (batch.length === 500 || batchSize + size > 32000) flush();
    if (!batch.length) queueMicrotask(flush);
    batch.push(copy);
    batchSize += size;
  };
  const handlers = new Map<string, (event: unknown) => void>();
  const timers = new Map<number, () => void>();
  let serial = 0;
  let stateHandler: ((state: unknown) => void) | undefined;
  const sdk = {
    data,
    state,
    onState(fn: (state: unknown) => void) {
      stateHandler = fn;
    },
    table(id: string, value: unknown) {
      send({ type: "table", id, value });
    },
    chart(id: string, value: unknown) {
      send({ type: "chart", id, value });
    },
    card(id: string, kind: string, value: unknown, variant?: string) {
      send({ type: "card", id, kind, value, variant });
    },
    on(id: string, event: string, fn: (event: unknown) => void) {
      handlers.set(`${id}:${event}`, fn);
    },
    text(id: string, text: unknown) {
      send({ type: "text", id, value: String(text) });
    },
    value(id: string, value: unknown) {
      send({ type: "value", id, value: String(value) });
    },
    visible(id: string, value: boolean) {
      send({ type: "visible", id, value });
    },
    save(value: unknown) {
      send({ type: "save", value });
    },
    request(text: string) {
      send({ type: "request", value: text });
    },
    every(ms: number, fn: () => void) {
      const id = ++serial;
      timers.set(id, fn);
      send({ type: "timer", id, ms });
    },
  };
  Object.defineProperty(globalThis, "comma", {
    value: sdk,
    writable: false,
    configurable: false,
  });
  globalThis.addEventListener("message", (event: MessageEvent) => {
    const message = event.data;
    if (message.type === "ping") post({ type: "pong", value: message.value });
    if (message.type === "state") {
      sdk.state = message.value;
      stateHandler?.(message.value);
    }
    if (message.type === "event")
      handlers.get(`${message.id}:${message.event}`)?.(message.value);
    if (message.type === "tick") timers.get(message.id)?.();
  });
  // Pass the entire immutable URL list to the native loader before it executes
  // untrusted code. Dependencies cannot modify subsequent import arguments.
  if (resources.length) loadDeclaredScripts(...resources);
}

/** The frame's bootstrap, serialized into `dynamicUiDocument`; exported for its tests. */
export function runtimeBootstrap(
  workerSource: string,
  createCards: typeof cardEngine,
  level: number,
  createDrawing: typeof viewDrawing
) {
  const messageEncoder = new TextEncoder();
  // eslint-disable-next-line unicorn/consistent-function-scoping -- This helper must travel with the serialized iframe bootstrap.
  const applyTheme = (theme: Record<string, unknown> | undefined) => {
    if (theme && typeof theme === "object") {
      const scheme = theme.scheme === "dark" ? "dark" : "light";
      document.documentElement.style.colorScheme = scheme;
      // The card tokens' own dark values, for a host that resolves none.
      document.documentElement.dataset.commaScheme = scheme;
      for (const name of [
        "warm",
        "motion-enter",
        "motion-feedback",
        "motion-stagger",
        "motion-ease",
        "background",
        "surface",
        "shadow",
        "success",
        "danger",
        "foreground",
        "secondary",
        "muted",
        "border",
        "accent",
        "font",
        "space",
        "radius",
        "size",
        "h2",
        "h3",
        "metric",
        "small",
        "control",
      ]) {
        const value = theme[name];
        if (
          typeof value === "string" &&
          value.length < 300 &&
          !/[;{}]|url\(/i.test(value)
        )
          document.documentElement.style.setProperty(`--comma-${name}`, value);
      }
    }
  };
  // Card templates read Comma tokens the host resolved for the current theme.
  // eslint-disable-next-line unicorn/consistent-function-scoping -- This helper must travel with the serialized iframe bootstrap.
  const applyTokens = (tokens: unknown) => {
    if (!tokens || typeof tokens !== "object") return;
    for (const [name, value] of Object.entries(tokens as Record<string, unknown>)) {
      if (
        /^--(?:(?:color|spacing|radius|text|container|border-width|shadow|motion|font-weight|opacity)-[a-z0-9-]{1,48}|comma-icon-stroke-width)$/.test(
          name
        ) &&
        typeof value === "string" &&
        value.length < 300 &&
        !/[;{}]|url\(/i.test(value)
      )
        document.documentElement.style.setProperty(name, value);
    }
  };
  const tags = new Set(
    "section div p span h2 h3 strong small label button input select option ul li table thead tbody tr th td br progress comma-chart comma-icon img link script a".split(
      " "
    )
  );
  const attributes = new Set(
    "id title aria-label for type value min max step checked disabled selected hidden class name src href alt rel".split(
      " "
    )
  );
  // eslint-disable-next-line unicorn/consistent-function-scoping -- This helper must travel with the serialized iframe bootstrap.
  const countNodes = (root: Node) => {
    const walker = document.createTreeWalker(root, NodeFilter.SHOW_ALL);
    let total = 0;
    while (walker.nextNode()) total++;
    return total;
  };

  let initialized = false;
  const cleanups: Array<() => void> = [];
  const runCleanups = () => {
    while (cleanups.length) cleanups.pop()?.();
  };
  let teardown = runCleanups;
  const onWindow = <K extends keyof WindowEventMap>(
    type: K,
    listener: (event: WindowEventMap[K]) => void,
    options?: boolean | AddEventListenerOptions
  ) => {
    window.addEventListener(type, listener, options);
    cleanups.push(() => window.removeEventListener(type, listener, options));
  };
  const onDocument = <K extends keyof DocumentEventMap>(
    type: K,
    listener: (event: DocumentEventMap[K]) => void,
    options?: boolean | AddEventListenerOptions
  ) => {
    document.addEventListener(type, listener, options);
    cleanups.push(() => document.removeEventListener(type, listener, options));
  };
  const onInitial = (initial: MessageEvent) => {
    if (
      !initialized &&
      initial.source === parent &&
      initial.data?.type === "comma-ui:hello"
    ) {
      parent.postMessage({ type: "comma-ui:ready" }, "*");
      return;
    }
    if (
      initialized ||
      initial.source !== parent ||
      initial.data?.type !== "comma-ui:init" ||
      initial.ports.length !== 1
    )
      return;
    initialized = true;
    window.removeEventListener("message", onInitial);
    const port = initial.ports[0]!;
    let worker: Worker | undefined;
    let cards: CardEngine | undefined;
    let locale =
      typeof initial.data.locale === "string" ? initial.data.locale.slice(0, 35) : "";
    let copy = initial.data.copy;
    const localeBindings: Array<() => void> = [];
    const bindLocale = (refresh: () => void) => {
      localeBindings.push(refresh);
      refresh();
    };
    // Card progress from init or, later, from another open copy of this widget.
    let cardProgress: unknown;
    let stopped = false;
    let windowStart = performance.now();
    let count = 0;
    let pendingPing: string | undefined;
    let pingAt = 0;
    let onViewState: ((next: unknown) => void) | undefined;
    let resizeObserver: ResizeObserver | undefined;
    let mutationObserver: MutationObserver | undefined;
    const timers: number[] = [];
    const send = (message: unknown) => port.postMessage(message);
    // The wheel scrolls the chat natively: this frame never scrolls, so the
    // browser chains the gesture to the transcript. The host only learns that
    // the reader moved it, so following stops instead of pulling back to the
    // tail. A blocking listener lets this message leave before the chained
    // scroll does. Only native input crosses; Worker messages cannot.
    const onWheel = (event: WheelEvent) => {
      if (stopped || !event.isTrusted || event.ctrlKey) return;
      send({
        type: "wheel",
        deltaX: event.deltaX,
        deltaY: event.deltaY,
        deltaMode: event.deltaMode,
      });
    };
    onDocument("wheel", onWheel, { passive: false });
    onDocument(
      "click",
      (event) => {
        const link =
          event.target instanceof Element ? event.target.closest("a[href]") : null;
        if (!link) return;
        event.preventDefault();
        if (stopped || !event.isTrusted) return;
        const url = new URL(link.getAttribute("href")!);
        if (url.protocol === "https:" && !url.username && !url.password)
          send({ type: "open-link", url: url.href });
      },
      true
    );
    // A right-click on a link asks the host for the menu chat gives its own
    // links; the host cannot see events inside this frame.
    onDocument(
      "contextmenu",
      (event) => {
        const link =
          event.target instanceof Element ? event.target.closest("a[href]") : null;
        if (!link) return;
        event.preventDefault();
        if (stopped || !event.isTrusted) return;
        const url = new URL(link.getAttribute("href")!);
        if (url.protocol === "https:" && !url.username && !url.password)
          send({
            type: "link-menu",
            url: url.href,
            x: event.clientX,
            y: event.clientY,
          });
      },
      true
    );
    // Hovering or focusing a link asks the host for the preview chat gives its
    // own links, with the link's text and box in frame coordinates. A pointer
    // hover wins over focus. Losing both, or Escape, sends a null url.
    let pointerLink: Element | null = null;
    let focusLink: Element | null = null;
    let reportedLink: Element | null = null;
    let dismissedLink: Element | null = null;
    // Readable text only: card rows lead with an aria-hidden brand mark.
    // eslint-disable-next-line unicorn/consistent-function-scoping -- This helper must travel with the serialized iframe bootstrap.
    const linkLabel = (link: Element) => {
      const walker = document.createTreeWalker(link, NodeFilter.SHOW_TEXT);
      const parts: string[] = [];
      for (let node = walker.nextNode(); node; node = walker.nextNode())
        if (!node.parentElement?.closest('[aria-hidden="true"]'))
          parts.push(node.textContent ?? "");
      return parts.join(" ").replaceAll(/\s+/g, " ").trim().slice(0, 200);
    };
    const reportLink = () => {
      const active = pointerLink ?? focusLink;
      if (active !== dismissedLink) dismissedLink = null;
      const link = active === dismissedLink ? null : active;
      if (link === reportedLink) return;
      reportedLink = link;
      let url: URL | undefined;
      try {
        url = link ? new URL(link.getAttribute("href")!) : undefined;
      } catch {
        url = undefined;
      }
      if (!link || !url || url.protocol !== "https:" || url.username || url.password) {
        send({ type: "link-hover", url: null });
        return;
      }
      const box = link.getBoundingClientRect();
      send({
        type: "link-hover",
        url: url.href,
        label: linkLabel(link),
        x: box.x,
        y: box.y,
        width: box.width,
        height: box.height,
      });
    };
    // eslint-disable-next-line unicorn/consistent-function-scoping -- This helper must travel with the serialized iframe bootstrap.
    const linkOf = (target: EventTarget | null) =>
      target instanceof Element ? target.closest("a[href]") : null;
    // eslint-disable-next-line unicorn/consistent-function-scoping -- This helper must travel with the serialized iframe bootstrap.
    const leaves = (link: Element, next: EventTarget | null) =>
      !(next instanceof Node) || !link.contains(next);
    onDocument(
      "pointerover",
      (event) => {
        if (stopped || !event.isTrusted || event.pointerType === "touch") return;
        pointerLink = linkOf(event.target);
        reportLink();
      },
      true
    );
    onDocument(
      "pointerout",
      (event) => {
        if (stopped || !event.isTrusted || !pointerLink) return;
        if (!leaves(pointerLink, event.relatedTarget)) return;
        pointerLink = null;
        reportLink();
      },
      true
    );
    onDocument(
      "focusin",
      (event) => {
        if (stopped || !event.isTrusted) return;
        focusLink = linkOf(event.target);
        reportLink();
      },
      true
    );
    onDocument(
      "focusout",
      (event) => {
        if (stopped || !event.isTrusted || !focusLink) return;
        if (!leaves(focusLink, event.relatedTarget)) return;
        focusLink = null;
        reportLink();
      },
      true
    );
    onDocument(
      "keydown",
      (event) => {
        if (stopped || !event.isTrusted || event.key !== "Escape" || !reportedLink)
          return;
        dismissedLink = reportedLink;
        reportLink();
      },
      true
    );
    const cleanupRuntime = () => {
      if (stopped) return;
      stopped = true;
      runCleanups();
      resizeObserver?.disconnect();
      mutationObserver?.disconnect();
      worker?.terminate();
      cards?.dispose();
      timers.forEach(clearInterval);
      document.body.replaceChildren();
    };
    teardown = cleanupRuntime;
    const stop = (reason: string) => {
      if (stopped) return;
      cleanupRuntime();
      send({ type: "error", reason });
    };
    try {
      const {
        payload,
        state,
        theme,
        icons,
        logos,
        tokens,
        seed,
        timeZone,
        cardState,
        mapTiles,
        mapCredit,
        mapSnapshots,
        picture,
      } = initial.data;
      applyTokens(tokens);
      cardProgress = cardState;
      // Templates load on the first comma.card call; authored-only widgets never build them.
      const cardsFor = () =>
        (cards ??= createCards({
          seed: typeof seed === "string" ? seed.slice(0, 200) : "",
          locale,
          timeZone: typeof timeZone === "string" ? timeZone.slice(0, 64) : "",
          copy: copy && typeof copy === "object" ? copy : {},
          icons: icons && typeof icons === "object" ? icons : {},
          // Map cards draw these tiles; a host may name its own provider and credit,
          // or draw each map's base itself.
          ...(mapSnapshots === true
            ? {
                mapSnapshots: true,
                mapCredit: typeof mapCredit === "string" ? mapCredit.slice(0, 80) : "",
              }
            : typeof mapTiles === "string" && /^https:\/\/[^\s"'<>]+$/.test(mapTiles)
              ? {
                  mapTiles,
                  mapCredit:
                    typeof mapCredit === "string" ? mapCredit.slice(0, 80) : "",
                }
              : {
                  mapTiles:
                    "https://webrd0{s}.is.autonavi.com/appmaptile?lang=zh_cn&size=1&scale=2&style=8&x={x}&y={y}&z={z}",
                  mapCredit: "© 高德地图",
                }),
          state: cardProgress,
          send: (message: CardOutgoing) => send(message),
        }));
      const isDeclarative =
        payload &&
        typeof payload === "object" &&
        typeof payload.view === "object" &&
        payload.view !== null &&
        !Array.isArray(payload.view) &&
        typeof payload.view.type === "string";
      if (!payload || !Number.isInteger(payload.version) || payload.version < 1)
        throw Error("Invalid UI payload");
      // A widget names the lowest runtime level that shows it (level.ts).
      // Check it before payload shape so newer widgets report a version mismatch
      // instead of "Invalid UI payload" when a future level omits html/script.
      if (payload.version > level) throw Error("UI needs a newer runtime");
      if (
        (!isDeclarative &&
          (typeof payload.html !== "string" || typeof payload.script !== "string")) ||
        JSON.stringify(payload).length > 262144
      )
        throw Error("Invalid UI payload");
      // A picture is drawn unseen, so it runs no program.
      if (picture === true && !isDeclarative) throw Error("UI has no picture");
      const content = document.createElement("div");
      content.className = "wc-root";
      content.style.display = "flow-root";
      document.body.append(content);
      if (isDeclarative) {
        // Declarative Level 4 view tree, drawn here on iOS and Android: no Worker. The tree is
        // built once; a state change runs the bindings that read state (text,
        // visibility, control values), so a control keeps its element, focus and
        // drag. It follows viewTree.ts and DeclarativeUiView.tsx.
        type Scalar = string | number | boolean | null;
        // A hyphen is minus in `{expr}`, so a key never holds one (viewTree.ts).
        const stateKeyRe = /^[a-zA-Z_][a-zA-Z0-9_.]{0,63}$/;
        // eslint-disable-next-line unicorn/consistent-function-scoping -- This helper must travel with the serialized iframe bootstrap.
        const validKey = (k: unknown): k is string =>
          typeof k === "string" && k !== "__proto__" && stateKeyRe.test(k);
        const cleanState = (raw: unknown): Record<string, Scalar> => {
          const out: Record<string, Scalar> = {};
          if (!raw || typeof raw !== "object" || Array.isArray(raw)) return out;
          let n = 0;
          for (const [k, v] of Object.entries(raw as Record<string, unknown>)) {
            if (n >= 128) break;
            if (!validKey(k)) continue;
            if (
              v === null ||
              typeof v === "boolean" ||
              typeof v === "string" ||
              (typeof v === "number" && Number.isFinite(v))
            ) {
              out[k] = v;
              n++;
            }
          }
          return out;
        };
        let viewState: Record<string, Scalar> = {
          ...cleanState(payload.state),
          ...cleanState(state),
        };
        // The widget's own value: `constructor` or `toString` is never state.
        const own = (k: string): Scalar | undefined =>
          Object.prototype.hasOwnProperty.call(viewState, k) ? viewState[k] : undefined;
        // eslint-disable-next-line unicorn/consistent-function-scoping -- This helper must travel with the serialized iframe bootstrap.
        const fmtNum = (n: number) => {
          if (!Number.isFinite(n)) return "0";
          const c = Number(n.toPrecision(12));
          return Object.is(c, -0) ? "0" : String(c);
        };
        // eslint-disable-next-line unicorn/consistent-function-scoping -- This helper must travel with the serialized iframe bootstrap.
        const fmtScalar = (v: Scalar | undefined) =>
          typeof v === "boolean"
            ? v
              ? "true"
              : "false"
            : typeof v === "number"
              ? fmtNum(v)
              : typeof v === "string"
                ? v
                : "";
        // eslint-disable-next-line unicorn/consistent-function-scoping -- This helper must travel with the serialized iframe bootstrap.
        const truthy = (v: Scalar | undefined) =>
          typeof v === "boolean"
            ? v
            : typeof v === "number"
              ? Number.isFinite(v) && v !== 0
              : typeof v === "string" && v.trim().length > 0;
        // eslint-disable-next-line unicorn/consistent-function-scoping -- This helper must travel with the serialized iframe bootstrap.
        const toNum = (v: Scalar | undefined) => {
          if (typeof v === "number" && Number.isFinite(v)) return v;
          if (typeof v === "boolean") return v ? 1 : 0;
          if (typeof v === "string" && v.trim()) {
            const p = Number(v);
            if (Number.isFinite(p)) return p;
          }
          return 0;
        };
        const evalNum = (src: string): number | null => {
          const s = src.trim();
          if (!s || s.length > 128) return null;
          const toks: Array<{ k: string; v: string | number }> = [];
          for (let i = 0; i < s.length; ) {
            const ch = s[i]!;
            if (/\s/.test(ch)) {
              i++;
              continue;
            }
            if ("+-*/(),".includes(ch)) {
              toks.push({ k: "o", v: ch });
              i++;
              continue;
            }
            if ((ch >= "0" && ch <= "9") || ch === ".") {
              let j = i,
                dots = 0;
              while (
                j < s.length &&
                ((s[j]! >= "0" && s[j]! <= "9") || (s[j] === "." && dots++ === 0))
              )
                j++;
              const n = Number(s.slice(i, j));
              if (!Number.isFinite(n)) return null;
              toks.push({ k: "n", v: n });
              i = j;
              continue;
            }
            if (/[a-zA-Z_]/.test(ch)) {
              let j = i;
              while (j < s.length && /[a-zA-Z0-9_.]/.test(s[j]!)) j++;
              toks.push({ k: "i", v: s.slice(i, j) });
              i = j;
              continue;
            }
            return null;
          }
          let pos = 0,
            ops = 0;
          const tick = () => {
            if (++ops > 32) throw Error("ops");
          };
          const add = (d: number): number => {
            if (d > 12) throw Error("d");
            let l = mul(d + 1);
            while (
              toks[pos]?.k === "o" &&
              (toks[pos]!.v === "+" || toks[pos]!.v === "-")
            ) {
              const op = toks[pos++]!.v;
              tick();
              const r = mul(d + 1);
              l = op === "+" ? l + r : l - r;
              if (!Number.isFinite(l)) l = 0;
            }
            return l;
          };
          const mul = (d: number): number => {
            if (d > 12) throw Error("d");
            let l = un(d + 1);
            while (
              toks[pos]?.k === "o" &&
              (toks[pos]!.v === "*" || toks[pos]!.v === "/")
            ) {
              const op = toks[pos++]!.v;
              tick();
              const r = un(d + 1);
              l = op === "*" ? l * r : r === 0 ? 0 : l / r;
              if (!Number.isFinite(l)) l = 0;
            }
            return l;
          };
          const un = (d: number): number => {
            if (d > 12) throw Error("d");
            if (toks[pos]?.k === "o" && toks[pos]!.v === "-") {
              pos++;
              tick();
              const v = -un(d + 1);
              return Number.isFinite(v) ? v : 0;
            }
            if (toks[pos]?.k === "o" && toks[pos]!.v === "+") {
              pos++;
              tick();
              return un(d + 1);
            }
            const t = toks[pos++];
            if (!t) throw Error("eof");
            if (t.k === "n") return t.v as number;
            if (t.k === "o" && t.v === "(") {
              const v = add(d + 1);
              if (toks[pos++]?.v !== ")") throw Error(")");
              return v;
            }
            if (t.k === "i") {
              if (toks[pos]?.k === "o" && toks[pos]!.v === "(") {
                pos++;
                tick();
                const args: number[] = [];
                if (toks[pos]?.v !== ")") {
                  while (true) {
                    if (args.length >= 2) throw Error("args");
                    args.push(add(d + 1));
                    if (toks[pos]?.v === ",") {
                      pos++;
                      continue;
                    }
                    break;
                  }
                }
                if (toks[pos++]?.v !== ")") throw Error(")");
                const a = args[0] ?? 0,
                  b = args[1] ?? 0;
                if (t.v === "round" && args.length === 1) return Math.round(a);
                if (t.v === "round" && args.length === 2) {
                  const f = 10 ** Math.max(0, Math.min(6, Math.trunc(b)));
                  return Math.round(a * f) / f;
                }
                if (t.v === "floor" && args.length === 1) return Math.floor(a);
                if (t.v === "ceil" && args.length === 1) return Math.ceil(a);
                if (t.v === "abs" && args.length === 1) return Math.abs(a);
                if (t.v === "min" && args.length === 2) return Math.min(a, b);
                if (t.v === "max" && args.length === 2) return Math.max(a, b);
                throw Error("fn");
              }
              return toNum(own(t.v as string));
            }
            throw Error("tok");
          };
          try {
            const v = add(0);
            return pos === toks.length && Number.isFinite(v) ? v : null;
          } catch {
            return null;
          }
        };
        const interp = (tpl: string): string => {
          if (!tpl.includes("{") && !tpl.includes("}")) return tpl;
          let out = "";
          for (let i = 0; i < tpl.length; ) {
            if (tpl[i] === "{" && tpl[i + 1] === "{") {
              out += "{";
              i += 2;
              continue;
            }
            if (tpl[i] === "}" && tpl[i + 1] === "}") {
              out += "}";
              i += 2;
              continue;
            }
            if (tpl[i] === "{") {
              const end = tpl.indexOf("}", i + 1);
              if (end > i + 1) {
                const inner = tpl.slice(i + 1, end).trim();
                if (validKey(inner) && own(inner) !== undefined) {
                  out += fmtScalar(own(inner));
                  i = end + 1;
                  continue;
                }
                const n = evalNum(inner);
                if (n !== null) {
                  out += fmtNum(n);
                  i = end + 1;
                  continue;
                }
              }
            }
            out += tpl[i++];
          }
          return out;
        };
        const checkWhen = (w: unknown): boolean => {
          if (typeof w !== "string") return true;
          const t = w.trim();
          if (!t || t.length > 80) return true;
          // This frame draws a view in a chat, never in a Home tile.
          const sized = /^\$size\s*(!=|=)([\s\S]*)$/.exec(t);
          if (sized) {
            const named = sized[2]!.split("|").some((name) => name.trim() === "chat");
            return sized[1] === "!=" ? !named : named;
          }
          const ne = t.indexOf("!=");
          if (ne > 0) {
            const k = t.slice(0, ne).trim();
            return validKey(k) && fmtScalar(own(k)) !== t.slice(ne + 2).trim();
          }
          const eq = t.indexOf("=");
          if (eq > 0) {
            const k = t.slice(0, eq).trim();
            return validKey(k) && fmtScalar(own(k)) === t.slice(eq + 1).trim();
          }
          if (t.startsWith("!")) {
            const k = t.slice(1).trim();
            return validKey(k) && !truthy(own(k));
          }
          return validKey(t) && truthy(own(t));
        };
        // What reads state, run again on each change.
        const bindings: Array<() => void> = [];
        const bind = (run: () => void) => {
          run();
          bindings.push(run);
        };
        // Saves this frame sent whose echo has not come back, oldest first.
        let sent: string[] = [];
        let settle: number | undefined;
        const save = () => {
          if (settle !== undefined) clearTimeout(settle);
          settle = undefined;
          const text = JSON.stringify(viewState);
          sent = [...sent.slice(-15), text];
          send({ type: "save", value: viewState });
        };
        // A press saves at once; a drag saves when it pauses or ends.
        const commit = (next: Record<string, Scalar>, drag = false) => {
          viewState = next;
          for (const run of bindings) run();
          if (!drag) save();
          else {
            if (settle !== undefined) clearTimeout(settle);
            settle = window.setTimeout(save, 160);
          }
        };
        const with1 = (k: string, v: Scalar) => ({ ...viewState, [k]: v });
        let nodeCount = 0;
        let chartSeq = 0;
        const draw = createDrawing();
        const svgNs = "http://www.w3.org/2000/svg";
        // What the part being built stands in, as DeclarativeUiView.tsx's contexts say:
        // the room its figures are laid out for and the type its row of figures shares.
        type Around = {
          room: number;
          /** Figures of a row stand on one line at their foot. */
          even?: boolean;
          cap?: () => number;
        };
        let around: Around = { room: draw.VIEW_ROOM.chat };
        const within = <T>(next: Partial<Around>, build: () => T): T => {
          const held = around;
          around = { ...held, ...next };
          try {
            return build();
          } finally {
            around = held;
          }
        };
        // eslint-disable-next-line unicorn/consistent-function-scoping -- This helper must travel with the serialized iframe bootstrap.
        const el = (tag: string, cls?: string) => {
          const e = document.createElement(tag);
          if (cls) e.className = cls;
          return e;
        };
        const words = (tag: string, cls: string | undefined, tpl: unknown) => {
          const e = el(tag, cls);
          const t = String(tpl ?? "");
          if (t.includes("{") || t.includes("}"))
            bind(() => (e.textContent = interp(t)));
          else e.textContent = t;
          return e;
        };
        // eslint-disable-next-line @typescript-eslint/no-explicit-any
        const kids = (into: HTMLElement, list: any, depth: number) => {
          for (const c of Array.isArray(list) ? list : []) {
            const r = buildNode(c, depth + 1);
            if (r) into.append(r);
          }
          return into;
        };
        // eslint-disable-next-line unicorn/consistent-function-scoping -- This helper must travel with the serialized iframe bootstrap.
        const toneClass = (tone: unknown) =>
          tone === "success"
            ? "success"
            : tone === "error"
              ? "danger"
              : tone === "brand"
                ? "primary"
                : tone === "warning" || tone === "info"
                  ? tone
                  : "";
        // eslint-disable-next-line unicorn/consistent-function-scoping -- This helper must travel with the serialized iframe bootstrap.
        const thin = (color: string, pct: number) =>
          `color-mix(in srgb, ${color} ${pct}%, transparent)`;
        const inkAt = (pct: number) => thin("var(--color-text-primary)", pct);
        // The colour a drawing takes in a tone; the ink where it names none.
        const TONES: Record<string, string> = {
          neutral: inkAt(86),
          muted: inkAt(40),
          brand: "var(--wc-accent)",
          info: "var(--color-blue-500)",
          success: "var(--color-fg-success-primary)",
          warning: "var(--color-fg-warning-primary)",
          error: "var(--color-fg-error-primary)",
        };
        const toneInk = (tone: unknown) =>
          (typeof tone === "string" && Object.hasOwn(TONES, tone)
            ? TONES[tone]
            : undefined) ?? TONES.neutral!;
        // A drawing's own tone, else the ink.
        const hueOf = (tone: unknown) => {
          const fill = toneInk(tone);
          return {
            toned: typeof tone === "string" && tone !== "neutral",
            fill,
            depths: [fill, thin(fill, 55), thin(fill, 32), thin(fill, 18)],
          };
        };
        const SERIES = [
          "var(--color-text-primary)",
          "var(--wc-accent)",
          inkAt(40),
          inkAt(20),
        ];
        // Runs `fn` now, and at each change of the state where one of `templates` reads it.
        const live = (templates: unknown[], fn: () => void) =>
          templates.some((t) => typeof t === "string" && /[{}]/.test(t))
            ? bind(fn)
            : fn();
        const svgEl = (tag: string, props: Record<string, string | number>) => {
          const e = document.createElementNS(svgNs, tag);
          for (const [k, v] of Object.entries(props)) e.setAttribute(k, String(v));
          return e;
        };
        // A value a drawing shows: a number, or a template's.
        const amount = (v: unknown) =>
          typeof v === "number"
            ? v
            : (evalNum(String(v ?? "").replace(/^\{|\}$/g, "")) ?? 0);
        const figureOf = (n: { value?: unknown; unit?: unknown }) =>
          draw.figureWords(
            typeof n.value === "number" ? n.value : interp(String(n.value ?? "")),
            typeof n.unit === "string" ? interp(n.unit) : ""
          );
        const legendOf = (keys: Array<{ color: string; label: string }>) => {
          const legend = el("div", "dv-legend");
          for (const k of keys) {
            const item = el("small", "dv-key");
            item.style.setProperty("--wc-key", k.color);
            item.textContent = k.label;
            legend.append(item);
          }
          return legend;
        };
        // eslint-disable-next-line unicorn/consistent-function-scoping -- This helper must travel with the serialized iframe bootstrap.
        const gapOf = (g: unknown, fallback: "sm" | "md" | "lg") =>
          ({
            xs: "var(--spacing-xs)",
            sm: "var(--spacing-sm)",
            md: "var(--spacing-md)",
            lg: "var(--spacing-lg)",
          })[g === "xs" || g === "sm" || g === "md" || g === "lg" ? g : fallback];
        // eslint-disable-next-line unicorn/consistent-function-scoping -- This helper must travel with the serialized iframe bootstrap.
        const alignOf = (a: unknown) =>
          a === "start"
            ? "flex-start"
            : a === "end"
              ? "flex-end"
              : a === "center"
                ? "center"
                : a === "stretch"
                  ? "stretch"
                  : "";
        // eslint-disable-next-line unicorn/consistent-function-scoping -- This helper must travel with the serialized iframe bootstrap.
        const observedText = (iso: unknown) => {
          if (typeof iso !== "string") return "";
          const ms = Date.parse(iso);
          if (!Number.isFinite(ms)) return "";
          try {
            return new Intl.DateTimeFormat(locale || undefined, {
              timeZone:
                typeof timeZone === "string" && timeZone
                  ? timeZone.slice(0, 64)
                  : undefined,
              month: "short",
              day: "numeric",
              hour: "2-digit",
              minute: "2-digit",
            }).format(ms);
          } catch {
            return "";
          }
        };
        // How long ago, in the words the app's rows use; a time ahead is a date.
        const sinceText = (iso: unknown) => {
          const ms = typeof iso === "string" ? Date.parse(iso) : Number.NaN;
          if (!Number.isFinite(ms)) return "";
          const seconds = Math.round((Date.now() - ms) / 1000);
          if (seconds <= -60) return observedText(iso);
          const zh = /^zh/i.test(locale);
          if (seconds < 60) return zh ? "刚刚" : "now";
          const minutes = Math.round(seconds / 60);
          if (minutes < 60) return zh ? `${minutes} 分钟` : `${minutes}m`;
          const hours = Math.round(minutes / 60);
          if (hours < 24) return zh ? `${hours} 小时` : `${hours}h`;
          const days = Math.round(hours / 24);
          return zh ? `${days} 天` : `${days}d`;
        };
        // A service's logo or a glyph of the app's own set by its name, null for one it
        // lacks. A glyph takes its part's tone, else the weather's own colour.
        const glyph = (name: unknown, tone?: ViewTone): HTMLElement | null => {
          if (typeof name !== "string") return null;
          const logo = logos && Object.hasOwn(logos, name) ? logos[name] : undefined;
          const markup =
            logo ?? (icons && Object.hasOwn(icons, name) ? icons[name] : undefined);
          if (typeof markup !== "string") return null;
          const box = el("span");
          const named = draw.iconTone(name, tone);
          if (logo) box.style.color = "var(--color-text-primary)";
          else if (named && named !== "neutral") box.style.color = toneInk(named);
          box.setAttribute("data-comma-icon", name as string);
          box.setAttribute("aria-hidden", "true");
          // nosem: javascript.browser.security.insecure-document-method, javascript.browser.security.insecure-innerhtml -- markup of the app's own icon set, chosen by an own key
          box.innerHTML = markup;
          return box;
        };
        // A `status` as its glyph, read out by its name; in a badge its words say it.
        const statusGlyph = (status: ViewStatus, said: boolean) => {
          const mark = glyph(
            `status-${status}`,
            said ? draw.partTone({ status }) : undefined
          );
          if (!mark) return null;
          if (!said) return mark;
          const [en, cn] = {
            done: ["Done", "已完成"],
            active: ["In progress", "进行中"],
            waiting: ["Waiting", "等待中"],
            failed: ["Failed", "失败"],
            todo: ["Not started", "未开始"],
          }[status];
          mark.classList.add("dv-status");
          mark.removeAttribute("aria-hidden");
          mark.setAttribute("role", "img");
          bindLocale(() =>
            mark.setAttribute("aria-label", /^zh/i.test(locale) ? cn! : en!)
          );
          return mark;
        };
        const pill = (
          part: { tone?: ViewTone; status?: ViewStatus },
          label: unknown
        ) => {
          const box = el("span", `badge ${toneClass(draw.partTone(part))}`);
          const mark = part.status ? statusGlyph(part.status, false) : null;
          if (!mark) return words("span", box.className, label);
          box.classList.add("dv-pill-status");
          box.append(mark, words("span", undefined, label));
          return box;
        };
        // A person by name: the initials and the colour every client gives that name
        // (Avatar.tsx `getInitials`, TeamWorkspaceAvatar.tsx `workspaceTint`).
        // eslint-disable-next-line unicorn/consistent-function-scoping -- This helper must travel with the serialized iframe bootstrap.
        const faceOf = (name: string) => {
          const parts = name.trim().split(/\s+/).filter(Boolean);
          // eslint-disable-next-line unicorn/consistent-function-scoping -- This helper must travel with the serialized iframe bootstrap.
          const first = (part: string) => Array.from(part)[0] ?? "";
          const cjk =
            /[\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}\p{Script=Hangul}]/u;
          let hash = 0;
          for (const char of name)
            hash = (Math.imul(hash, 31) + char.codePointAt(0)!) >>> 0;
          const tints = [
            "--color-blue-500",
            "--color-indigo-500",
            "--color-violet-500",
            "--color-purple-500",
            "--color-fuchsia-500",
            "--color-pink-500",
            "--color-rose-500",
            "--color-orange-dark-500",
            "--color-green-600",
            "--color-teal-600",
            "--color-cyan-600",
            "--color-blue-light-600",
          ];
          return {
            initials: cjk.test(name)
              ? first(parts.join(""))
              : parts.map(first).slice(0, 2).join("").toUpperCase(),
            tint: `var(${tints[hash % tints.length]})`,
          };
        };
        const faces = (people: string[]) => {
          const pile = el("span", people.length > 1 ? "dv-faces dv-pile" : "dv-faces");
          pile.setAttribute("role", "img");
          live(people, () => {
            const names = people.map(interp);
            const { shown, more } = draw.facePile(names);
            pile.setAttribute("aria-label", names.join(", "));
            pile.replaceChildren(
              ...shown.map((name) => {
                const { initials, tint } = faceOf(name);
                const face = el("i", "dv-face");
                face.textContent = initials;
                face.style.background = tint;
                return face;
              })
            );
            if (more > 0)
              pile.append(
                Object.assign(el("i", "dv-face dv-face-more"), {
                  textContent: `+${more}`,
                })
              );
          });
          return pile;
        };
        // eslint-disable-next-line unicorn/consistent-function-scoping -- This helper must travel with the serialized iframe bootstrap.
        const namesOf = (people: unknown): string[] =>
          Array.isArray(people)
            ? people.flatMap((p) => {
                if (typeof p === "string") return [p];
                if (
                  p &&
                  typeof p === "object" &&
                  typeof (p as { name?: unknown }).name === "string"
                ) {
                  return [(p as { name: string }).name];
                }
                return [];
              })
            : [];
        const act = (a: Record<string, unknown> | undefined) => {
          if (!a || typeof a !== "object") return;
          if (a.set && typeof a.set === "object") {
            commit({ ...viewState, ...cleanState(a.set) });
          } else if (validKey(a.toggle)) {
            commit(with1(a.toggle, !truthy(own(a.toggle))));
          } else if (validKey(a.inc)) {
            let v = toNum(own(a.inc)) + (typeof a.by === "number" ? a.by : 1);
            if (typeof a.min === "number") v = Math.max(a.min, v);
            if (typeof a.max === "number") v = Math.min(a.max, v);
            if (Number.isFinite(v)) commit(with1(a.inc, Number(v.toPrecision(12))));
          } else if (typeof a.request === "string") {
            const lines = Object.entries(viewState)
              .map(([k, v]) => `${k}: ${fmtScalar(v)}`)
              .join("\n");
            const text = a.request
              .split("{$state}")
              .map(interp)
              .join(lines)
              .trim()
              .slice(0, 4000);
            if (text) send({ type: "request", value: text });
          } else if (typeof a.openUrl === "string") {
            try {
              const u = new URL(a.openUrl);
              if (u.protocol === "https:" && !u.username && !u.password)
                send({ type: "open-link", url: u.href });
            } catch {
              /* ignore */
            }
          }
        };
        // A value in a tone, set in mono, with its optional badge (kv, table cells).
        const figure = (
          tag: string,
          v: unknown,
          tone: unknown,
          mono: unknown,
          badge: unknown
        ) => {
          const box = el(tag);
          const val =
            typeof v === "number"
              ? Object.assign(el("span"), { textContent: fmtNum(v) })
              : v === null || v === undefined
                ? Object.assign(el("span"), { textContent: "—" })
                : words("span", undefined, String(v));
          const tc = toneClass(tone);
          if (tc) val.classList.add(tc);
          if (mono === true) val.classList.add("dv-mono");
          box.append(val);
          if (typeof badge === "string" && badge) {
            box.classList.add("dv-with-badge");
            box.append(words("span", `badge ${tc}`, badge));
          }
          return box;
        };
        // A chart as a small drawing, its shape alone: DeclarativeUiView.tsx's
        // DeclarativeMicroChart at the chat's size.
        const microChart = (
          // eslint-disable-next-line @typescript-eslint/no-explicit-any
          n: any,
          labels: string[],
          named: Array<{ name: string; values: number[] }>
        ) => {
          const total = labels.length;
          const hue = hueOf(n.tone);
          const { series, starts, mark, every } = draw.microChart(
            { ...n, labels, series: named },
            "chat",
            around.room
          );
          const inks = hue.toned ? hue.depths : [hue.fill, ...SERIES.slice(1)];
          const inkOf = (si: number) => inks[si % inks.length]!;
          const point = hue.toned ? hue.fill : "var(--wc-accent)";
          const x = (i: number) => (total === 1 ? 50 : (i / (total - 1)) * 100);
          const rows = draw.dotRows(total);
          const told = (si: number, i: number) =>
            `${named[si]?.name ? `${named[si].name}, ` : ""}${labels[i]}: ${
              Array.isArray(n.from)
                ? `${draw.formatFigure(Number(n.from[i]) || 0)}–`
                : ""
            }${draw.formatFigure(named[si]?.values[i] ?? 0)}`;
          const fig = el("figure", "dv-micro-chart");
          fig.style.setProperty("--wc-point", point);
          if (n.chart === "dots") {
            const plot = el("div", "dv-dots");
            plot.style.gridTemplateColumns = `repeat(${Math.ceil(total / rows)}, minmax(0, 1fr))`;
            series[0]!.forEach((v, i) => {
              const dot = el("i", i === mark ? "dv-one dv-one-on" : "dv-one");
              dot.title = told(0, i);
              dot.style.maxWidth = rows === 1 ? "var(--spacing-2xl)" : ".875rem";
              dot.style.background =
                v > 0
                  ? thin(hue.fill, 35 + 65 * v)
                  : hue.toned
                    ? thin(hue.fill, 16)
                    : inkAt(8);
              plot.append(dot);
            });
            fig.append(plot);
          } else if (n.chart === "line") {
            const plot = el("div", "dv-spark");
            const band = el("div", "dv-spark-band");
            const id = `dv-spark-${++chartSeq}`;
            const svg = svgEl("svg", {
              viewBox: "0 0 100 100",
              preserveAspectRatio: "none",
              class: "dv-line",
              role: "img",
              "aria-label": String(n.title || named[0]?.name || "Line chart"),
            });
            const at = x(mark) / 100;
            const stops = (grad: Element, list: Array<[number, number]>) => {
              for (const [offset, opacity] of list)
                grad.append(
                  svgEl("stop", {
                    offset,
                    "stop-color": inkOf(0),
                    "stop-opacity": opacity,
                  })
                );
              return grad;
            };
            const defs = svgEl("defs", {});
            defs.append(
              stops(
                svgEl("linearGradient", {
                  id: `${id}-line`,
                  gradientUnits: "userSpaceOnUse",
                  x1: 0,
                  y1: 0,
                  x2: 100,
                  y2: 0,
                }),
                [
                  [0, 0.3],
                  [at, 1],
                  ...(mark < total - 1 ? [[at, 0.3] as [number, number]] : []),
                ]
              ),
              stops(
                svgEl("linearGradient", {
                  id: `${id}-wash`,
                  x1: 0,
                  y1: 0,
                  x2: 0,
                  y2: 1,
                }),
                [
                  [0, 0.16],
                  [1, 0],
                ]
              )
            );
            svg.append(defs);
            for (let si = series.length - 1; si >= 0; si--) {
              const pts = series[si]!.map((v, i) => [x(i), (1 - v) * 100] as const);
              const d = draw.monotonePath(pts);
              if (si === 0 && pts.length > 1)
                svg.append(
                  svgEl("path", {
                    d: `${d} L${pts[pts.length - 1]![0]} 112 L${pts[0]![0]} 112 Z`,
                    fill: `url(#${id}-wash)`,
                  })
                );
              svg.append(
                svgEl("path", {
                  d,
                  fill: "none",
                  stroke: si === 0 ? `url(#${id}-line)` : inkOf(si),
                  "stroke-width": si === 0 ? 2.25 : 1.5,
                  "vector-effect": "non-scaling-stroke",
                  "stroke-linecap": "round",
                  "stroke-linejoin": "round",
                })
              );
            }
            band.append(svg);
            const top = `${(1 - (series[0]![mark] ?? 0)) * 100}%`;
            if (mark < total - 1) {
              const drop = el("i", "dv-drop");
              drop.style.left = `${x(mark)}%`;
              drop.style.top = top;
              band.append(drop);
            }
            const dot = el("i", "dv-dot dv-dot-large");
            dot.style.left = `${x(mark)}%`;
            dot.style.top = top;
            band.append(dot);
            plot.append(band);
            fig.append(plot);
          } else {
            const plot = el("div", "dv-spark dv-pills");
            plot.style.gridTemplateColumns = `repeat(${total}, minmax(0, 1fr))`;
            labels.forEach((_label, i) => {
              const slot = el("div");
              series.forEach((values, si) => {
                const [a, b] = [starts?.[i] ?? 0, values[i] ?? 0];
                const lane = el("i");
                lane.title = told(si, i);
                lane.style.width = `${64 / series.length}%`;
                lane.style.maxWidth = total <= 4 ? "var(--spacing-3xl)" : ".625rem";
                if (typeof n.max === "number")
                  lane.style.background = hue.toned ? thin(hue.fill, 14) : inkAt(6);
                const bar = el("i");
                bar.style.bottom = `${Math.min(a, b) * 100}%`;
                bar.style.height = `${Math.abs(b - a) * 100}%`;
                bar.style.background =
                  mark >= 0 && i !== mark
                    ? hue.toned
                      ? thin(hue.fill, 30)
                      : inkAt(16)
                    : inkOf(si);
                lane.append(bar);
                slot.append(lane);
              });
              plot.append(slot);
            });
            fig.append(plot);
          }
          const all = every && (n.chart !== "dots" || rows === 1);
          const axis = el("div", all ? "dv-micro dv-under" : "dv-micro dv-tips");
          if (all) {
            axis.style.gridTemplateColumns = `repeat(${total}, minmax(0, 1fr))`;
            if (n.chart === "dots") axis.style.columnGap = "var(--spacing-xs)";
          }
          labels.forEach((label, i) => {
            if (!all && i > 0 && i < total - 1) return;
            const lab = el("span", i === mark ? "dv-hot" : undefined);
            lab.textContent = label;
            axis.append(lab);
          });
          fig.append(axis);
          if (named.length > 1)
            fig.append(
              legendOf(named.map((sr, si) => ({ color: inkOf(si), label: sr.name })))
            );
          return fig;
        };
        // eslint-disable-next-line @typescript-eslint/no-explicit-any
        const buildNode = (n: any, depth: number): HTMLElement | null => {
          if (depth > 20) throw Error("UI tree exceeds its depth budget");
          if (++nodeCount > 500) throw Error("UI tree exceeds its node budget");
          if (!n || typeof n !== "object") return null;
          const built = buildTyped(n, depth);
          if (built && typeof n.when === "string") {
            const when = n.when;
            bind(() => (built.hidden = !checkWhen(when)));
          }
          return built;
        };
        // eslint-disable-next-line @typescript-eslint/no-explicit-any
        const buildTyped = (n: any, depth: number): HTMLElement | null => {
          switch (n.type) {
            case "stack": {
              const d = kids(el("div", "stack dv-stack"), n.children, depth);
              d.style.gap = gapOf(n.gap, "md");
              if (alignOf(n.align)) d.style.alignItems = alignOf(n.align);
              if (!n.align || n.align === "stretch") d.classList.add("dv-wide");
              return d;
            }
            case "row": {
              const d = el("div", "row");
              d.style.gap = gapOf(n.gap, "md");
              d.style.alignItems = alignOf(n.align) || "center";
              if (n.justify === "between") d.style.justifyContent = "space-between";
              if (n.justify === "end") d.style.justifyContent = "flex-end";
              d.style.flexWrap = n.wrap === false ? "nowrap" : "wrap";
              return kids(d, n.children, depth);
            }
            case "grid": {
              const d = el("div", "dv-grid");
              const cols = Math.min(4, Math.max(1, Number(n.cols) || 2));
              d.style.gridTemplateColumns = `repeat(${cols}, minmax(0, 1fr))`;
              // eslint-disable-next-line @typescript-eslint/no-explicit-any
              const parts: any[] = (Array.isArray(n.children) ? n.children : []).filter(
                (c: unknown) => c && typeof c === "object"
              );
              // What the state hides takes no part in how the rest is set.
              // eslint-disable-next-line @typescript-eslint/no-explicit-any
              const seen = (c: any) =>
                c && (typeof c.when !== "string" || checkWhen(c.when));
              const welled = () => parts.some((c) => c.type === "inset" && seen(c));
              const whole = around.room;
              const roomOf = (wells: boolean) =>
                (whole - (cols - 1) * (wells ? 8 : 16)) / cols;
              const lay = () => {
                const wells = welled();
                d.classList.toggle("dv-wells", wells);
                d.style.gap = wells ? gapOf(n.gap, "sm") : "";
                if (!wells) d.style.rowGap = gapOf(n.gap, "lg");
              };
              if (parts.some((c) => typeof c.when === "string")) bind(lay);
              else lay();
              const most = around.cap;
              // Figures side by side are one size: the one the longest of them takes.
              const cap = () => {
                const wells = welled();
                const top = (most?.() ?? (cols >= 3 ? 24 : 30)) as 24 | 30;
                return Math.min(
                  top,
                  ...parts
                    .filter(seen)
                    .flatMap((c) =>
                      c.type === "inset" && Array.isArray(c.children)
                        ? c.children.filter(seen)
                        : [c]
                    )
                    .filter((c) => c?.type === "metric")
                    .map((c) => {
                      const { value, unit } = figureOf(c);
                      const room = roomOf(wells) - (wells ? 16 : 0);
                      return draw.figureSize(value, unit, room, top);
                    })
                );
              };
              const even = draw.levelFigures(parts, seen);
              return within({ room: roomOf(welled()), cap, even }, () =>
                kids(d, parts, depth)
              );
            }
            case "surface": {
              const s = el("section", "card dv-surface");
              if (n.density === "compact") s.classList.add("dv-compact");
              if (typeof n.title === "string") s.setAttribute("aria-label", n.title);
              const tone = draw.partTone(n);
              const people = namesOf(n.people);
              const sided = n.meta || n.badge || n.status || people.length > 0;
              const mark = glyph(n.icon, tone);
              if (mark || n.title || n.subtitle || sided) {
                const head = el("div", "widget-head dv-head");
                const lead = el("div", "dv-head-lead");
                const left = el("div", "dv-head-text");
                if (n.title) left.append(words("h2", "dv-title", n.title));
                if (n.subtitle) left.append(words("small", "widget-meta", n.subtitle));
                if (mark) {
                  const box = el("span", "dv-head-icon");
                  box.append(mark);
                  lead.append(box);
                }
                lead.append(left);
                head.append(lead);
                if (sided) {
                  const right = el("div", "row dv-head-side");
                  if (n.meta) right.append(words("small", "widget-meta", n.meta));
                  const standing = n.badge
                    ? pill(n, n.badge)
                    : n.status
                      ? statusGlyph(n.status, true)
                      : null;
                  if (standing) right.append(standing);
                  if (people.length > 0) right.append(faces(people));
                  head.append(right);
                }
                s.append(head);
              }
              s.append(kids(el("div", "widget-body dv-body"), n.children, depth));
              const seen = observedText(n.observedAt);
              if (n.source || seen) {
                const foot = el("div", "spread dv-foot");
                foot.append(
                  n.source ? words("small", undefined, n.source) : el("small")
                );
                if (seen) {
                  const t = el("time");
                  bindLocale(() => {
                    t.textContent = observedText(n.observedAt);
                  });
                  t.setAttribute("datetime", String(n.observedAt));
                  foot.append(t);
                }
                s.append(foot);
              }
              return s;
            }
            case "inset": {
              const d = within({ room: around.room - 16 }, () =>
                kids(el("div", "dv-subcard"), n.children, depth)
              );
              d.style.gap = gapOf(n.gap, "sm");
              return d;
            }
            case "list": {
              const ul = el("ul", "dv-list");
              for (const it of Array.isArray(n.items) ? n.items : []) {
                if (!it || typeof it !== "object") continue;
                const li = el("li");
                const press =
                  it.action && it.action.expand !== true && it.action.refresh !== true;
                const row = el(press ? "button" : "div", "dv-row");
                if (press) {
                  (row as HTMLButtonElement).type = "button";
                  row.addEventListener("click", () => act(it.action));
                }
                const tone = draw.partTone(it);
                const people = namesOf(it.people);
                const marks = draw.rowMarks({ ...it, people }, n.marker);
                if (marks.numbered) {
                  // (its number is counted by the style, over the rows that show)
                  const step = el("span", "dv-row-no");
                  step.setAttribute("aria-hidden", "true");
                  row.append(step);
                  if (!it.subtitle) row.classList.add("dv-plain");
                }
                if (it.lead) row.append(words("small", "dv-row-when", it.lead));
                if (n.marker === "bar") {
                  const bar = el("i", "dv-row-bar");
                  bar.style.background =
                    tone && tone !== "neutral" ? toneInk(tone) : inkAt(20);
                  row.append(bar);
                }
                if (marks.lead) {
                  const lead = el("span", "dv-row-lead");
                  const dot = el("span", "dv-row-dot");
                  if (tone && tone !== "neutral") dot.style.color = toneInk(tone);
                  const mark =
                    marks.lead === "icon"
                      ? glyph(it.icon, tone)
                      : marks.lead === "status"
                        ? statusGlyph(it.status, true)
                        : marks.lead === "face"
                          ? faces(people)
                          : dot;
                  if (mark) {
                    lead.append(mark);
                    row.append(lead);
                  }
                }
                const main = el("span", "dv-row-text");
                main.append(words("span", "dv-row-title", it.title));
                if (it.subtitle) main.append(words("small", undefined, it.subtitle));
                row.append(main);
                const since = it.meta ? "" : sinceText(it.at);
                if (it.meta || since || it.badge || marks.endStatus || marks.endFaces) {
                  const end = el("small", "dv-row-end");
                  if (it.meta) end.append(words("span", undefined, it.meta));
                  else if (since) {
                    const elapsed = el("span");
                    bindLocale(() => {
                      elapsed.textContent = sinceText(it.at);
                    });
                    end.append(elapsed);
                  }
                  if (marks.endFaces) end.append(faces(people));
                  const standing = it.badge
                    ? pill(marks.endStatus ? it : { tone }, it.badge)
                    : marks.endStatus
                      ? statusGlyph(it.status, true)
                      : null;
                  if (standing) end.append(standing);
                  row.append(end);
                }
                li.append(row);
                if (typeof it.when === "string") {
                  const when = it.when;
                  bind(() => (li.hidden = !checkWhen(when)));
                }
                ul.append(li);
              }
              return ul;
            }
            case "divider":
              return el("div", "divider");
            case "text": {
              const tag =
                n.role === "title"
                  ? "h2"
                  : n.role === "heading"
                    ? "h3"
                    : n.role === "caption"
                      ? "small"
                      : "p";
              const strong: string[] = (
                Array.isArray(n.emphasis) ? n.emphasis : []
              ).filter((p: unknown) => typeof p === "string" && p);
              const e = strong.length
                ? el(tag, "dv-text")
                : words(tag, "dv-text", n.text);
              // The phrases of `emphasis` in ink, as viewTree.ts emphasisRuns cuts them.
              if (strong.length)
                bind(() => {
                  const text = interp(String(n.text ?? ""));
                  const phrases = strong.map(interp).filter(Boolean);
                  const runs: Node[] = [];
                  let plain = 0;
                  for (let i = 0; i < text.length; ) {
                    const hit = phrases.reduce(
                      (best, p) =>
                        p.length > best.length && text.startsWith(p, i) ? p : best,
                      ""
                    );
                    if (!hit) {
                      i++;
                      continue;
                    }
                    if (i > plain)
                      runs.push(document.createTextNode(text.slice(plain, i)));
                    runs.push(
                      Object.assign(el("strong", "dv-strong"), { textContent: hit })
                    );
                    i += hit.length;
                    plain = i;
                  }
                  if (plain < text.length)
                    runs.push(document.createTextNode(text.slice(plain)));
                  e.replaceChildren(...runs);
                });
              const most = Math.trunc(Number(n.lines));
              if (most >= 1) {
                e.classList.add("dv-clamp");
                e.style.webkitLineClamp = String(Math.min(6, most));
              }
              if (n.role === "title") e.classList.add("dv-text-title");
              if (n.role === "mono") e.classList.add("dv-mono");
              if (n.role === "label") e.classList.add("dv-label");
              if (n.bold === true) e.classList.add("dv-bold");
              if (n.tone && n.tone !== "neutral" && toneClass(n.tone))
                e.classList.add(toneClass(n.tone));
              if (n.muted === true) e.classList.add("muted");
              return e;
            }
            case "metric": {
              const box = el("div", "dv-metric");
              if (n.label) box.append(words("span", "dv-metric-label", n.label));
              const val = el("div", "dv-value");
              const [digits, unit] = [el("span"), el("span", "unit")];
              val.append(digits);
              const { room, cap } = around;
              // The row's shared type rests on every figure of the row, so on the state.
              live(cap ? ["{}"] : [n.value, n.unit], () => {
                const said = figureOf(n);
                const type = draw.figureSize(
                  said.value,
                  said.unit,
                  room,
                  (cap?.() ?? 30) as 30
                );
                digits.textContent = said.value;
                unit.textContent = said.unit;
                if (said.unit) val.append(unit);
                else unit.remove();
                val.dataset.type = String(type);
              });
              box.append(val);
              const d = n.delta && typeof n.delta === "object" ? n.delta : undefined;
              if (d || n.caption) {
                const foot = el("div", "row dv-metric-foot");
                if (d) {
                  const dir =
                    d.direction === "down" || d.direction === "flat"
                      ? d.direction
                      : "up";
                  const good = typeof d.good === "boolean" ? d.good : dir !== "down";
                  const change = el(
                    "span",
                    `dv-delta ${dir === "flat" ? "muted" : good ? "success" : "danger"}`
                  );
                  const arrow = dir === "down" ? "↓ " : dir === "up" ? "↑ " : "";
                  const tpl = String(d.value ?? "");
                  bind(() => (change.textContent = arrow + interp(tpl)));
                  foot.append(change);
                }
                if (n.caption) foot.append(words("small", "sub", n.caption));
                box.append(foot);
              }
              if (around.even) box.classList.add("dv-even");
              return box;
            }
            case "badge":
              return pill(n, n.label);
            case "gauge": {
              // A value on a curved scale: DeclarativeUiView.tsx's DeclarativeGauge.
              const dense = around.cap !== undefined && around.room < 120;
              const hue = hueOf(n.tone);
              const arc = n.style === "arc";
              const d = dense ? (arc ? 80 : 64) : arc ? 160 : 128;
              const w = d >= 128 ? 12 : 7;
              const min = typeof n.min === "number" ? n.min : 0;
              const max = typeof n.max === "number" ? n.max : 100;
              const ends = Array.isArray(n.ends) && n.ends.length ? n.ends : undefined;
              const pathAt = (share: number) =>
                draw.gaugePath(arc ? "arc" : "ring", d, w, share);
              const track = pathAt(1);
              const tall = draw.gaugeTall(arc ? "arc" : "ring", d, w, !!ends);
              const wrap = el("div", "dv-gauge");
              const dial = el("div", "dv-dial");
              dial.style.width = `${d}px`;
              dial.style.height = `${tall}px`;
              const svg = svgEl("svg", {
                viewBox: `0 0 ${d} ${tall}`,
                width: d,
                height: tall,
                fill: "none",
                "stroke-width": w,
                "stroke-linecap": "round",
                "aria-hidden": "true",
              });
              const filled = svgEl("path", { stroke: hue.fill });
              const knob = svgEl("circle", { r: w * 0.28 });
              svg.append(
                svgEl("path", {
                  d: track.path,
                  stroke: hue.toned ? thin(hue.fill, 18) : inkAt(8),
                }),
                filled,
                knob
              );
              const said = el(
                "div",
                arc ? "dv-dial-said dv-dial-foot" : "dv-dial-said"
              );
              if (!arc) said.style.height = `${d}px`;
              const value = el("strong");
              said.append(value);
              if (n.label && !arc && !dense) {
                const label = words("small", "dv-micro", n.label);
                label.style.maxWidth = `${d - w * 3.5}px`;
                said.append(label);
              }
              live([n.value, n.valueText], () => {
                const share =
                  max > min
                    ? Math.max(0, Math.min(1, (amount(n.value) - min) / (max - min)))
                    : 0;
                const at = pathAt(share);
                filled.setAttribute("d", share > 0 ? at.path : "");
                knob.setAttribute("cx", String(at.end[0]));
                knob.setAttribute("cy", String(at.end[1]));
                knob.setAttribute(
                  "fill",
                  share > 0 ? "var(--color-bg-popup-secondary)" : hue.fill
                );
                const shown =
                  typeof n.valueText === "string"
                    ? interp(n.valueText)
                    : `${Math.round(share * 100)}%`;
                value.textContent = shown;
                const long = Array.from(shown).length;
                value.dataset.type =
                  d < 96 ? "14" : long > 7 ? "15" : long > 4 ? "20" : "24";
              });
              dial.append(svg, said);
              const tips = (label: unknown) => {
                const line = el("div", "dv-tips dv-micro");
                if (ends) line.append(words("span", undefined, ends[0]));
                if (label !== undefined)
                  line.append(words("span", "dv-tips-label", label));
                if (ends) line.append(words("span", undefined, ends[1]));
                return line;
              };
              wrap.append(dial);
              if (ends && !arc) {
                const line = tips(undefined);
                line.classList.add("dv-dial-ends");
                dial.append(line);
              } else if (arc ? ends || n.label : dense && n.label) {
                const line = tips(n.label ?? "");
                line.style.width = `${d}px`;
                wrap.append(line);
              }
              return wrap;
            }
            case "progress": {
              // One bar: filled, in equal pieces (`steps`) or shared out with a key
              // (`segments`). Under way is not a warning, so the accent is the ink here.
              const wrap = el("div", "stack dv-tight");
              const max = typeof n.max === "number" && n.max > 0 ? n.max : 100;
              const hue = hueOf(n.tone === "brand" ? "neutral" : n.tone);
              const ground = hue.toned ? thin(hue.fill, 18) : inkAt(8);
              // eslint-disable-next-line @typescript-eslint/no-explicit-any
              const segments: any[] | undefined = Array.isArray(n.segments)
                ? n.segments
                : undefined;
              const steps =
                Number.isInteger(n.steps) && n.steps > 0
                  ? Math.min(12, n.steps)
                  : undefined;
              const at = () => Math.max(0, Math.min(max, amount(n.value ?? 0)));
              if (n.label || n.valueText || (!segments && !steps)) {
                const head = el("div", "spread dv-bar-head");
                head.append(words("span", undefined, n.label ?? ""));
                const shown = el("strong");
                head.append(shown);
                live([n.value, n.valueText], () => {
                  shown.textContent =
                    typeof n.valueText === "string"
                      ? interp(n.valueText)
                      : segments
                        ? ""
                        : `${Math.round((at() / max) * 100)}%`;
                });
                wrap.append(head);
              }
              if (segments) {
                const { shares, rest } = draw.segmentShares(
                  segments.map((g) => ({ label: "", value: Number(g?.value) || 0 })),
                  typeof n.max === "number" ? n.max : undefined
                );
                const colorOf = (i: number) =>
                  segments[i]?.tone
                    ? toneInk(segments[i].tone)
                    : hue.depths[i % hue.depths.length]!;
                const bar = el("div", "dv-segments");
                bar.setAttribute("aria-hidden", "true");
                const part = (share: number, color: string) => {
                  if (share <= 0) return;
                  const piece = el("i");
                  piece.style.flex = `${share} 1 0`;
                  piece.style.background = color;
                  bar.append(piece);
                };
                shares.forEach((share, i) => part(share, colorOf(i)));
                part(rest, ground);
                const keys = el("div", "dv-legend dv-shares");
                segments.forEach((g, i) => {
                  const key = el("small", "dv-key");
                  key.style.setProperty("--wc-key", colorOf(i));
                  key.append(
                    words("span", undefined, g?.label),
                    words(
                      "strong",
                      undefined,
                      g?.valueText ?? draw.formatFigure(Number(g?.value))
                    )
                  );
                  keys.append(key);
                });
                wrap.append(bar, keys);
              } else if (steps) {
                const bar = el("div", "dv-steps");
                bar.setAttribute("aria-hidden", "true");
                const fills = Array.from({ length: steps }, () => {
                  const piece = el("i");
                  piece.style.background = ground;
                  const fill = el("i");
                  fill.style.background = hue.fill;
                  piece.append(fill);
                  bar.append(piece);
                  return fill;
                });
                live([n.value], () =>
                  fills.forEach((fill, i) => {
                    const share = Math.max(0, Math.min(1, (at() / max) * steps - i));
                    fill.style.width = `${share * 100}%`;
                  })
                );
                wrap.append(bar);
              } else {
                const p = document.createElement("progress");
                p.max = max;
                p.style.setProperty("--wc-fill", hue.fill);
                live([n.value], () => (p.value = at()));
                wrap.append(p);
              }
              return wrap;
            }
            case "kv": {
              const items = Array.isArray(n.items) ? n.items : [];
              const stacked = draw.stacksValues(items);
              const ul = el("ul", stacked ? "dv-kv dv-said" : "dv-kv");
              for (const it of items) {
                const li = el("li", stacked ? "list-item" : "list-item spread");
                li.append(words("small", "muted", it.label));
                li.append(figure("strong", it.value, it.tone, it.mono, it.badge));
                ul.append(li);
              }
              return ul;
            }
            case "table": {
              const table = el("table", "comma-data-table");
              const cols: string[] = (Array.isArray(n.columns) ? n.columns : []).map(
                (c: unknown) => String(c ?? "")
              );
              const rows: unknown[] = Array.isArray(n.rows) ? n.rows : [];
              // A column of figures lines up on the right unless the author aligns it.
              // eslint-disable-next-line unicorn/consistent-function-scoping -- This helper must travel with the serialized iframe bootstrap.
              const isFigure = (v: unknown) => {
                if (typeof v === "number") return true;
                if (typeof v !== "string") return false;
                return /^[+\-−$€£¥]*\d/.test(v.trim());
              };
              const aligns = cols.map((_c, ci) => {
                const given = Array.isArray(n.align) ? n.align[ci] : undefined;
                if (given === "left" || given === "center" || given === "right")
                  return given;
                if (ci === 0 || rows.length === 0) return "left";
                return rows.every((row) => {
                  const cell = Array.isArray(row) ? row[ci] : undefined;
                  return isFigure(
                    cell && typeof cell === "object"
                      ? (cell as { text?: unknown }).text
                      : cell
                  );
                })
                  ? "right"
                  : "left";
              });
              const htr = el("tr");
              cols.forEach((col, ci) => {
                const th = words("th", undefined, col);
                th.style.textAlign = aligns[ci] === "left" ? "start" : aligns[ci]!;
                htr.append(th);
              });
              const thead = el("thead");
              thead.append(htr);
              table.append(thead);
              const tbody = el("tbody");
              for (const row of rows) {
                const tr = el("tr");
                (Array.isArray(row) ? row : []).forEach((cell: unknown, ci: number) => {
                  const obj =
                    cell && typeof cell === "object"
                      ? (cell as Record<string, unknown>)
                      : null;
                  const td = figure(
                    "td",
                    obj ? obj.text : cell,
                    obj?.tone,
                    obj?.mono,
                    obj?.badge
                  );
                  // The phone's stacked table shows each cell's column before it.
                  td.dataset.commaLabel = cols[ci] ? interp(cols[ci]!) : "";
                  td.style.textAlign =
                    aligns[ci] === "left" ? "start" : (aligns[ci] ?? "start");
                  tr.append(td);
                });
                tbody.append(tr);
              }
              table.append(tbody);
              return table;
            }
            case "chart": {
              // A chart drawn as DeclarativeUiView.tsx draws it: an ink line over a
              // soft wash with only its latest point marked in the accent, or pill
              // bars with the peak solid; dashed grid lines at round values from a
              // floor under values close together (viewTree.ts chartDomain).
              const labels: string[] = (Array.isArray(n.labels) ? n.labels : []).map(
                (l: unknown) => String(l ?? "")
              );
              const series: Array<{ name: string; values: number[] }> = (
                Array.isArray(n.series)
                  ? n.series
                  : Array.isArray(n.values)
                    ? [{ name: "", values: n.values }]
                    : []
              ).map((sr: { name?: unknown; values?: unknown }) => ({
                name: String(sr?.name ?? ""),
                values: (Array.isArray(sr?.values) ? sr.values : []).map(
                  (v: unknown) => (typeof v === "number" && Number.isFinite(v) ? v : 0)
                ),
              }));
              const pointCount = labels.length;
              if (pointCount === 0 || series.length === 0) return null;
              if (draw.isMicroChart(n, "chat")) {
                const micro = microChart(n, labels, series);
                if (n.title) {
                  const cap = el("figcaption", "spread dv-micro-cap");
                  cap.append(words("small", undefined, n.title ?? ""));
                  if (n.unit) cap.append(words("small", undefined, n.unit));
                  micro.prepend(cap);
                }
                return micro;
              }
              const [base, top] = draw.chartDomain(
                series.flatMap((sr) => sr.values.slice(0, pointCount))
              );
              const ticks = draw.chartTicks(base, top);
              const said = typeof n.unit === "string" ? n.unit : undefined;
              const sign = draw.isCurrencySign(said) ? said.trim() : "";
              const tail = draw.tightUnit(said);
              const show = (v: number) =>
                `${v < 0 ? "-" : ""}${sign}${draw.formatFigure(Math.abs(v))}${tail}`;
              const single = series.length === 1;
              const first = series[0]!.values;
              let peak = -1;
              first.slice(0, pointCount).forEach((v, i) => {
                if (peak < 0 || v > first[peak]!) peak = i;
              });
              const last = Math.min(first.length, pointCount) - 1;
              const isLine = n.chart === "line";
              const yAt = (v: number) =>
                (1 - (Math.max(base, v) - base) / (top - base)) * 100;
              const xAt = (i: number) =>
                isLine
                  ? pointCount === 1
                    ? 50
                    : (i / (pointCount - 1)) * 100
                  : ((i + 0.5) / pointCount) * 100;
              const hue = hueOf(n.tone);
              const inks = hue.toned ? hue.depths : SERIES;
              const inkOf = (si: number) => inks[si % inks.length]!;
              const point = hue.toned ? hue.fill : "var(--wc-accent)";
              // eslint-disable-next-line unicorn/consistent-function-scoping -- This helper must travel with the serialized iframe bootstrap.
              const place = (e: HTMLElement, pct: number) => {
                e.style.left = `${pct}%`;
                e.style.transform =
                  pct <= 8
                    ? "none"
                    : pct >= 92
                      ? "translateX(-100%)"
                      : "translateX(-50%)";
              };
              const fig = el("figure", "comma-chart dv-chart");
              fig.style.setProperty("--wc-point", point);
              const beside = sign || tail ? "" : said;
              if (n.title || beside) {
                const cap = el("figcaption", "dv-chart-cap");
                if (n.title) cap.append(words("strong", "dv-chart-title", n.title));
                if (beside) cap.append(words("small", "muted", beside));
                fig.append(cap);
              }
              const plot = el("div", "dv-plot");
              const yAxis = el("div", "dv-y");
              const tickLabels = ticks.length > 0 ? ticks.map(show) : ["0"];
              for (const tl of tickLabels) {
                const ySizer = el("span", "dv-y-sizer");
                ySizer.setAttribute("aria-hidden", "true");
                ySizer.textContent = tl;
                yAxis.append(ySizer);
              }
              const yBand = el("div", "dv-band");
              for (const t of ticks) {
                const lab = el("span");
                lab.textContent = show(t);
                lab.style.top = `${yAt(t)}%`;
                yBand.append(lab);
              }
              yAxis.append(yBand);
              const area = el("div", "dv-area");
              const canvas = el("div", isLine ? "dv-canvas dv-inset" : "dv-canvas");
              const band = el("div", "dv-band");
              for (const t of ticks)
                if (t > base) {
                  const rule = el("i", "dv-grid-line");
                  rule.style.top = `${yAt(t)}%`;
                  band.append(rule);
                }
              const ns = svgNs;
              if (isLine) {
                const svg = document.createElementNS(ns, "svg");
                svg.setAttribute("viewBox", "0 0 100 100");
                svg.setAttribute("preserveAspectRatio", "none");
                svg.setAttribute("class", "dv-line");
                svg.setAttribute("role", "img");
                svg.setAttribute("aria-label", String(n.title ?? "Line chart"));
                const id = `dv-wash-${++chartSeq}`;
                const defs = document.createElementNS(ns, "defs");
                const grad = document.createElementNS(ns, "linearGradient");
                grad.setAttribute("id", id);
                grad.setAttribute("x1", "0");
                grad.setAttribute("y1", "0");
                grad.setAttribute("x2", "0");
                grad.setAttribute("y2", "1");
                for (const [off, op] of [
                  ["0", "0.09"],
                  ["1", "0"],
                ] as const) {
                  const gradStop = document.createElementNS(ns, "stop");
                  gradStop.setAttribute("offset", off);
                  gradStop.setAttribute("stop-color", inkOf(0));
                  gradStop.setAttribute("stop-opacity", op);
                  grad.append(gradStop);
                }
                defs.append(grad);
                svg.append(defs);
                for (let si = series.length - 1; si >= 0; si--) {
                  const pts = series[si]!.values.slice(0, pointCount).map(
                    (v, i) => [xAt(i), yAt(v)] as [number, number]
                  );
                  const d = draw.monotonePath(pts);
                  if (si === 0 && pts.length > 1) {
                    const wash = document.createElementNS(ns, "path");
                    wash.setAttribute(
                      "d",
                      `${d} L${pts[pts.length - 1]![0]} 100 L${pts[0]![0]} 100 Z`
                    );
                    wash.setAttribute("fill", `url(#${id})`);
                    svg.append(wash);
                  }
                  const line = document.createElementNS(ns, "path");
                  line.setAttribute("d", d);
                  line.setAttribute("fill", "none");
                  line.setAttribute("stroke", inkOf(si));
                  line.setAttribute("stroke-width", si === 0 ? "2.5" : "1.5");
                  line.setAttribute("vector-effect", "non-scaling-stroke");
                  line.setAttribute("stroke-linecap", "round");
                  line.setAttribute("stroke-linejoin", "round");
                  svg.append(line);
                }
                band.append(svg);
                if (last >= 0) {
                  const dot = el("i", "dv-dot");
                  dot.style.left = `${xAt(last)}%`;
                  dot.style.top = `${yAt(first[last]!)}%`;
                  band.append(dot);
                }
              } else {
                labels.forEach((label, i) => {
                  const slot = el("div", "dv-bars");
                  slot.style.left = `${(i / pointCount) * 100}%`;
                  slot.style.width = `${100 / pointCount}%`;
                  series.forEach((sr, si) => {
                    const v = sr.values[i] ?? base;
                    const bar = el(
                      "i",
                      single && i !== peak ? "dv-bar dv-bar-quiet" : "dv-bar"
                    );
                    bar.title = `${sr.name ? `${sr.name}, ` : ""}${label}: ${show(v)}`;
                    bar.style.height = `max(${100 - yAt(v)}%, var(--spacing-sm))`;
                    bar.style.width = `clamp(var(--spacing-sm), ${(56 / series.length).toFixed(2)}%, calc(var(--spacing-3xl) + var(--spacing-xs)))`;
                    if (!single || i === peak)
                      bar.style.background = inkOf(single ? 0 : si);
                    slot.append(bar);
                  });
                  band.append(slot);
                });
              }
              const mark = isLine ? last : single ? peak : -1;
              if (mark >= 0 && mark < first.length) {
                // Under a point its line falls into, clear of the line, where
                // there is room and no other line (DeclarativeUiView.tsx).
                const under =
                  isLine &&
                  last > 0 &&
                  first[last - 1]! > first[last]! &&
                  yAt(first[last]!) <= 75 &&
                  series
                    .slice(1)
                    .every((sr) => (sr.values[last] ?? first[last]!) >= first[last]!);
                const lab = el("span", under ? "dv-mark dv-mark-under" : "dv-mark");
                lab.textContent = show(first[mark]!);
                place(lab, xAt(mark));
                lab.style.top = `${yAt(first[mark]!)}%`;
                band.append(lab);
              }
              canvas.append(band, el("i", "dv-base"));
              // eslint-disable-next-line unicorn/consistent-function-scoping -- This helper must travel with the serialized iframe bootstrap.
              const canWrapLabel = (s: string) =>
                /[\s/\-·\u2E80-\u9FFF\uF900-\uFAFF\u3040-\u30FF\uAC00-\uD7AF]/.test(s);
              // eslint-disable-next-line unicorn/consistent-function-scoping -- This helper must travel with the serialized iframe bootstrap.
              const displayWidth = (s: string) => {
                let w = 0;
                for (const ch of s) w += (ch.codePointAt(0) ?? 0) >= 0x1100 ? 2 : 1;
                return w;
              };
              const barGrid = !isLine && pointCount <= 8;
              const xAxis = el(
                "div",
                barGrid ? "dv-x-grid" : isLine ? "dv-x dv-inset" : "dv-x"
              );
              if (barGrid) {
                xAxis.style.gridTemplateColumns = `repeat(${pointCount}, minmax(0, 1fr))`;
                labels.forEach((label, i) => {
                  const lab = el("span");
                  lab.textContent = label;
                  lab.title = label;
                  const cls: string[] = [];
                  if (!canWrapLabel(label)) cls.push("dv-x-single");
                  if (single && i === peak) cls.push("dv-hot");
                  if (cls.length > 0) lab.className = cls.join(" ");
                  xAxis.append(lab);
                });
              } else {
                const maxDispW = Math.max(0, ...labels.map(displayWidth));
                const maxSlots =
                  maxDispW > 12 || around.room < 240 ? 3 : maxDispW > 7 ? 4 : 5;
                const stride = Math.max(1, Math.ceil(pointCount / maxSlots));
                const stepPct = isLine
                  ? pointCount === 1
                    ? 100
                    : (stride / (pointCount - 1)) * 100
                  : (stride / pointCount) * 100;
                labels.forEach((label, i) => {
                  const shown = isLine
                    ? (pointCount - 1 - i) % stride === 0
                    : i % stride === 0;
                  if (!shown) return;
                  const lab = el("span");
                  lab.textContent = label;
                  lab.title = label;
                  if (isLine ? i === last : single && i === peak)
                    lab.className = "dv-hot";
                  const pct = xAt(i);
                  const isLeftEdge = pct <= 8;
                  const isRightEdge = pct >= 92;
                  const isEdge = isLeftEdge || isRightEdge;
                  const anchorPct =
                    !isLine && isLeftEdge ? 0 : !isLine && isRightEdge ? 100 : pct;
                  lab.style.maxWidth =
                    pointCount === 1
                      ? "100%"
                      : `calc(${(isEdge ? 0.64 : 0.72) * stepPct}% - 4px)`;
                  place(lab, anchorPct);
                  xAxis.append(lab);
                });
              }
              area.append(canvas, xAxis);
              plot.append(yAxis, area);
              fig.append(plot);
              if (series.length > 1) {
                fig.append(
                  legendOf(
                    series.map((sr, si) => ({ color: inkOf(si), label: sr.name }))
                  )
                );
              }
              return fig;
            }
            case "tabs": {
              const wrap = el("div", "stack");
              const items = Array.isArray(n.items) ? n.items : [];
              let local = String(n.active ?? items[0]?.id ?? "");
              const bar = el("div", "dv-tabs");
              bar.setAttribute("role", "tablist");
              wrap.append(bar);
              const current = () => {
                const b = validKey(n.bind) ? own(n.bind) : undefined;
                const id =
                  // eslint-disable-next-line @typescript-eslint/no-explicit-any
                  typeof b === "string" && items.some((it: any) => it.id === b)
                    ? b
                    : local;
                // eslint-disable-next-line @typescript-eslint/no-explicit-any
                return items.some((it: any) => it.id === id)
                  ? id
                  : String(items[0]?.id ?? "");
              };
              for (const it of items) {
                const b = words("button", undefined, it.label) as HTMLButtonElement;
                b.type = "button";
                b.setAttribute("role", "tab");
                if (typeof it.badge === "string" && it.badge)
                  b.append(words("span", "badge", it.badge));
                const panel = kids(el("div", "stack"), it.body, depth);
                panel.setAttribute("role", "tabpanel");
                bind(() => {
                  const on = current() === String(it.id);
                  b.setAttribute("aria-selected", String(on));
                  panel.hidden = !on;
                });
                b.addEventListener("click", () => {
                  local = String(it.id);
                  if (validKey(n.bind)) commit(with1(n.bind, local));
                  else for (const run of bindings) run();
                });
                bar.append(b);
                wrap.append(panel);
              }
              return wrap;
            }
            case "collapse": {
              const wrap = el("div", "stack dv-tight");
              let local = Boolean(n.open);
              const isOpen = () =>
                validKey(n.bind) && own(n.bind) !== undefined
                  ? truthy(own(n.bind))
                  : local;
              const b = el("button", "dv-disclosure") as HTMLButtonElement;
              b.type = "button";
              const label = el("span", "dv-head-text");
              label.append(words("strong", undefined, n.title));
              if (n.subtitle) label.append(words("small", "muted", n.subtitle));
              const mark = el("span", "muted");
              b.append(label, mark);
              const body = kids(el("div", "stack"), n.body, depth);
              bind(() => {
                const open = isOpen();
                b.setAttribute("aria-expanded", String(open));
                mark.textContent = open ? "▾" : "▸";
                body.hidden = !open;
              });
              b.addEventListener("click", () => {
                local = !isOpen();
                if (validKey(n.bind)) commit(with1(n.bind, local));
                else for (const run of bindings) run();
              });
              wrap.append(b, body);
              return wrap;
            }
            case "toggle": {
              const lbl = el("label", "spread dv-toggle");
              const text = el("span", "dv-head-text");
              text.append(words("span", undefined, n.label));
              if (n.note) text.append(words("small", "muted", n.note));
              lbl.append(text);
              const inp = document.createElement("input");
              inp.type = "checkbox";
              if (n.style !== "check") {
                inp.classList.add("dv-switch");
                inp.setAttribute("role", "switch");
              }
              bind(() => (inp.checked = truthy(own(n.bind))));
              inp.addEventListener("change", () => {
                if (validKey(n.bind)) commit(with1(n.bind, inp.checked));
              });
              lbl.append(inp);
              return lbl;
            }
            case "slider": {
              const wrap = el("div", "stack dv-tight");
              const head = el("div", "spread");
              head.append(words("span", undefined, n.label));
              const shown = el("strong");
              head.append(shown);
              const inp = document.createElement("input");
              inp.type = "range";
              inp.min = String(n.min);
              inp.max = String(n.max);
              inp.step = String(n.step ?? 1);
              inp.setAttribute("aria-label", String(n.label ?? ""));
              bind(() => {
                const raw = own(n.bind);
                const v = Math.max(
                  Number(n.min),
                  Math.min(
                    Number(n.max),
                    raw === undefined ? Number(n.min) : toNum(raw)
                  )
                );
                shown.textContent = `${fmtNum(v)}${n.unit ? ` ${n.unit}` : ""}`;
                if (inp.value !== String(v)) inp.value = String(v);
              });
              inp.addEventListener("input", () => {
                if (validKey(n.bind)) commit(with1(n.bind, Number(inp.value)), true);
              });
              inp.addEventListener("change", save);
              wrap.append(head, inp);
              return wrap;
            }
            case "stepper": {
              const row = el("div", "dv-stepper-bar");
              row.append(words("strong", undefined, n.label));
              const group = el("div", "row dv-stepper");
              const minus = el("button") as HTMLButtonElement;
              const plus = el("button") as HTMLButtonElement;
              const shown = el("strong");
              minus.type = plus.type = "button";
              minus.textContent = "−";
              plus.textContent = "+";
              minus.setAttribute("aria-label", `${String(n.label ?? "")} −`);
              plus.setAttribute("aria-label", `${String(n.label ?? "")} +`);
              const step = typeof n.step === "number" && n.step > 0 ? n.step : 1;
              const current = () => {
                const raw = own(n.bind);
                return Math.max(
                  Number(n.min),
                  Math.min(
                    Number(n.max),
                    raw === undefined ? Number(n.min) : toNum(raw)
                  )
                );
              };
              bind(() => {
                const v = current();
                shown.textContent = `${fmtNum(v)}${n.unit ? ` ${n.unit}` : ""}`;
                minus.disabled = v <= Number(n.min);
                plus.disabled = v >= Number(n.max);
              });
              const move = (by: number) => {
                const v = Math.max(
                  Number(n.min),
                  Math.min(Number(n.max), current() + by)
                );
                if (validKey(n.bind)) commit(with1(n.bind, Number(v.toPrecision(12))));
              };
              minus.addEventListener("click", () => move(-step));
              plus.addEventListener("click", () => move(step));
              group.append(minus, shown, plus);
              row.append(group);
              return row;
            }
            case "segmented": {
              const row = el("div", "spread");
              if (n.label) row.append(words("span", undefined, n.label));
              const bar = el("div", "dv-tabs");
              bar.setAttribute("role", "radiogroup");
              const options = Array.isArray(n.options) ? n.options : [];
              for (const o of options) {
                const b = words("button", undefined, o.label) as HTMLButtonElement;
                b.type = "button";
                b.setAttribute("role", "radio");
                bind(() => {
                  const raw = own(n.bind);
                  const cur =
                    // eslint-disable-next-line @typescript-eslint/no-explicit-any
                    typeof raw === "string" && options.some((x: any) => x.value === raw)
                      ? raw
                      : // An empty answer is one not given yet: nothing is chosen.
                        raw === ""
                        ? null
                        : String(options[0]?.value ?? "");
                  b.setAttribute("aria-selected", String(cur === String(o.value)));
                  b.setAttribute("aria-checked", String(cur === String(o.value)));
                });
                b.addEventListener("click", () => {
                  if (validKey(n.bind)) commit(with1(n.bind, String(o.value)));
                });
                bar.append(b);
              }
              row.append(bar);
              return row;
            }
            case "diff": {
              const wrap = el("div", "stack dv-tight");
              if (n.title) wrap.append(words("strong", undefined, n.title));
              wrap.classList.add("dv-region");
              const p = el("p", "dv-diff");
              for (const seg of Array.isArray(n.segments) ? n.segments : []) {
                const tag =
                  seg?.kind === "add" ? "ins" : seg?.kind === "del" ? "del" : "span";
                const part = el(tag);
                part.textContent = String(seg?.text ?? "");
                p.append(part);
              }
              const legend = el("div", "dv-legend");
              const said = (key: string, fallback: string) =>
                typeof copy?.[key] === "string" && copy[key].length <= 40
                  ? copy[key]
                  : fallback;
              const removed = el("small", "dv-del-dot");
              const added = el("small", "dv-add-dot");
              bindLocale(() => {
                removed.textContent = said("diffRemoved", "Removed");
                added.textContent = said("diffAdded", "Added");
              });
              legend.append(removed, added);
              wrap.append(p, legend);
              return wrap;
            }
            case "range_bar": {
              // A timeline: rules at the ticks through every lane, ink capsules on a
              // faint track, a band down through the lanes for a range in the accent;
              // the label column only when a range has a label.
              const wrap = el("div", "stack dv-tight dv-region");
              if (n.label) wrap.append(words("strong", undefined, n.label));
              const lo = Number(n.min),
                span = Number(n.max) - lo || 1;
              const at = (v: unknown) =>
                ((Math.max(lo, Math.min(Number(n.max), Number(v))) - lo) / span) * 100;
              const ranges = Array.isArray(n.ranges) ? n.ranges : [];
              const ticks = Array.isArray(n.ticks) ? n.ticks : [];
              // eslint-disable-next-line @typescript-eslint/no-explicit-any
              const labelled = ranges.some(
                (r: any) => typeof r?.label === "string" && r.label
              );
              const lanes = el("div", labelled ? "dv-lanes" : "dv-lanes dv-unlabelled");
              // eslint-disable-next-line unicorn/consistent-function-scoping -- This helper must travel with the serialized iframe bootstrap.
              const lane = (pct: number) =>
                `calc(var(--wc-lane-x) + (100% - var(--wc-lane-x)) * ${pct / 100})`;
              const tickAt = (k: number) =>
                ticks.length === 1 ? 0 : (k / (ticks.length - 1)) * 100;
              ticks.forEach((_t: unknown, k: number) => {
                const rule = el("i", "dv-rule");
                rule.style.left = lane(tickAt(k));
                lanes.append(rule);
              });
              for (const r of ranges)
                if (r?.tone === "brand" && Number(r.end) > Number(r.start)) {
                  const band = el("i", "dv-band-on");
                  band.style.left = lane(at(r.start));
                  band.style.width = `calc((100% - var(--wc-lane-x)) * ${(at(r.end) - at(r.start)) / 100})`;
                  lanes.append(band);
                }
              for (const r of ranges) {
                const row = el("div", "dv-range");
                if (labelled)
                  row.append(
                    words(
                      "small",
                      r?.tone === "brand" ? "dv-lane-on" : "muted",
                      r?.label ?? ""
                    )
                  );
                const track = el("div", "dv-track");
                const fill = el("div", `dv-fill ${r?.tone ?? ""}`);
                fill.style.left = `${at(r?.start)}%`;
                fill.style.width = `${at(r?.end) - at(r?.start)}%`;
                track.append(fill);
                row.append(track);
                lanes.append(row);
              }
              wrap.append(lanes);
              if (ticks.length) {
                const line = el(
                  "div",
                  labelled ? "dv-ticks" : "dv-ticks dv-unlabelled"
                );
                ticks.forEach((t: unknown, k: number) => {
                  const lab = words("small", "muted", t);
                  const pct = tickAt(k);
                  lab.style.left = lane(pct);
                  lab.style.transform =
                    k === 0
                      ? "none"
                      : k === ticks.length - 1
                        ? "translateX(-100%)"
                        : "translateX(-50%)";
                  line.append(lab);
                });
                wrap.append(line);
              }
              return wrap;
            }
            case "svg": {
              const m =
                typeof n.viewBox === "string"
                  ? /^\s*(-?\d+(?:\.\d+)?)\s+(-?\d+(?:\.\d+)?)\s+(\d+(?:\.\d+)?)\s+(\d+(?:\.\d+)?)\s*$/.exec(
                      n.viewBox
                    )
                  : null;
              if (
                !m ||
                !(Number(m[3]) > 0 && Number(m[4]) > 0) ||
                Number(m[3]) > 4096 ||
                Number(m[4]) > 4096
              )
                return null;
              const ns = svgNs;
              const svg = document.createElementNS(ns, "svg");
              svg.setAttribute("viewBox", `${m[1]} ${m[2]} ${m[3]} ${m[4]}`);
              svg.setAttribute("role", "img");
              svg.setAttribute("class", "dv-svg");
              if (typeof n.ariaLabel === "string")
                svg.setAttribute("aria-label", n.ariaLabel);
              const geometry: Record<string, string[]> = {
                circle: ["cx", "cy", "r"],
                line: ["x1", "y1", "x2", "y2"],
                rect: ["x", "y", "width", "height", "rx"],
                text: ["x", "y"],
              };
              const pathRe = /^[MmLlHhVvCcSsQqTtAaZz0-9eE+\-.,\s]{1,2000}$/;
              const pointsRe = /^[0-9eE+\-.,\s]{1,2000}$/;
              const shapes = Array.isArray(n.shapes) ? n.shapes : [];
              for (const sh of shapes.slice(0, 64)) {
                const type = sh?.type;
                if (
                  ![
                    "path",
                    "circle",
                    "line",
                    "rect",
                    "polyline",
                    "polygon",
                    "text",
                  ].includes(type)
                )
                  continue;
                const e = document.createElementNS(ns, type);
                for (const k of geometry[type] ?? [])
                  if (typeof sh[k] === "number" && Number.isFinite(sh[k]))
                    e.setAttribute(k, String(sh[k]));
                if (type === "path") {
                  if (typeof sh.d !== "string" || !pathRe.test(sh.d)) continue;
                  e.setAttribute("d", sh.d);
                }
                if (type === "polyline" || type === "polygon") {
                  if (typeof sh.points !== "string" || !pointsRe.test(sh.points))
                    continue;
                  e.setAttribute("points", sh.points);
                }
                const ink = toneInk(sh.tone);
                const solid = sh.fill === true || type === "text";
                e.setAttribute(
                  "fill",
                  draw.liesUnderWords(sh, shapes) ? thin(ink, 10) : solid ? ink : "none"
                );
                e.setAttribute("stroke", solid ? "none" : ink);
                e.setAttribute(
                  "stroke-width",
                  String(typeof sh.strokeWidth === "number" ? sh.strokeWidth : 1.5)
                );
                e.setAttribute("vector-effect", "non-scaling-stroke");
                e.setAttribute("stroke-linecap", "round");
                if (sh.dash === true) e.setAttribute("stroke-dasharray", "4 3");
                if (typeof sh.opacity === "number")
                  e.setAttribute("opacity", String(sh.opacity));
                if (type === "text") {
                  e.textContent = String(sh.text ?? "").slice(0, 200);
                  e.setAttribute(
                    "text-anchor",
                    ["start", "middle", "end"].includes(sh.anchor) ? sh.anchor : "start"
                  );
                  e.setAttribute(
                    "font-size",
                    String(typeof sh.size === "number" ? sh.size : 10)
                  );
                }
                svg.append(e);
              }
              const holder = el("div", "dv-region");
              holder.append(svg);
              return holder;
            }
            case "button": {
              if (n.action?.expand === true || n.action?.refresh === true) return null;
              const b = words(
                "button",
                n.variant === "primary"
                  ? "dv-pill primary"
                  : n.variant === "ghost"
                    ? "dv-pill ghost"
                    : "dv-pill",
                n.label
              ) as HTMLButtonElement;
              b.type = "button";
              b.addEventListener("click", () => act(n.action));
              return b;
            }
            case "link": {
              let url: URL;
              try {
                url = new URL(String(n.href ?? ""));
              } catch {
                return null;
              }
              if (url.protocol !== "https:" || url.username || url.password)
                return null;
              const a = el("a", "list-item spread dv-link") as HTMLAnchorElement;
              const text = el("span", "dv-head-text");
              text.append(words("strong", undefined, n.label));
              if (n.detail) text.append(words("small", "muted", n.detail));
              const arrow = el("span", "muted");
              arrow.textContent = "↗";
              a.append(text, arrow);
              a.href = url.href;
              return a;
            }
            default:
              return Array.isArray(n.children)
                ? kids(el("div", "stack"), n.children, depth)
                : null;
          }
        };
        // A save from another window shows here. This frame's own saves come
        // back too: those, and any older one still on its way, are already
        // shown or overtaken, so they never pull a control back.
        onViewState = (next) => {
          const text = JSON.stringify(next);
          const mine = sent.indexOf(text);
          if (mine >= 0) {
            sent = sent.slice(mine + 1);
            return;
          }
          viewState = { ...viewState, ...cleanState(next) };
          for (const run of bindings) run();
        };
        applyTheme(theme);
        const root = buildNode(payload.view, 0);
        // What the tree draws (table rows, chart parts, drawings) is bounded as an
        // authored widget is.
        if (root && countNodes(root) > 2000)
          throw Error("UI tree exceeds its node budget");
        if (root) content.append(root);
      } else {
        // Template content is inert. Never attach these parsed nodes to the document.
        const template = document.createElement("template");
        // nosem: javascript.browser.security.insecure-document-method, javascript.browser.security.insecure-innerhtml -- parsed in an inert template; only allowlisted tags and attributes are rebuilt from it, in a sandboxed opaque-origin frame
        template.innerHTML = payload.html;
        const externalScripts: string[] = [];
        let nodes = 0;
        let charts = 0;
        const ids = new Map<string, HTMLElement>();
        // A budget failure stops the whole widget, even inside one part's update.
        // eslint-disable-next-line unicorn/consistent-function-scoping -- This helper must travel with the serialized iframe bootstrap.
        const overBudget = (reason: string) =>
          Object.assign(Error(reason), { budget: true });
        // This bootstrap is serialized into the iframe; helpers must stay inside it.
        // eslint-disable-next-line unicorn/consistent-function-scoping
        const validateDepth = (node: Node, depth: number) => {
          if (depth > 20) throw overBudget("UI tree exceeds its depth budget");
          for (const child of node.childNodes) validateDepth(child, depth + 1);
        };
        const replaceContent = (element: HTMLElement, fragment: DocumentFragment) => {
          if (!content.contains(element))
            throw Error("UI update target is no longer present");
          // The shell the runtime puts around bare content is not the html's depth.
          let depth = 0;
          for (
            let parent = element.parentElement;
            parent && parent !== content;
            parent = parent.parentElement
          )
            if (!parent.classList.contains("comma-surface")) depth++;
          validateDepth(fragment, depth);
          // The html is at most 500 nodes. What the script renders into it (cards,
          // tables, text) is bounded per element, and by this for the widget.
          if (countNodes(content) - countNodes(element) + countNodes(fragment) > 2000)
            throw overBudget("UI tree exceeds its node budget");
          for (const [id, child] of ids) {
            if (child !== element && element.contains(child)) ids.delete(id);
          }
          element.replaceChildren(fragment);
        };
        const construct = (node: Node, depth: number): Node => {
          if (++nodes > 500 || depth > 20) throw Error("UI tree exceeds its budget");
          if (node.nodeType === Node.TEXT_NODE)
            return document.createTextNode(node.textContent ?? "");
          if (!(node instanceof HTMLElement) || !tags.has(node.localName))
            throw Error(
              `Unsupported UI element <${node instanceof Element ? node.localName : "unknown"}>`
            );
          if (node.localName === "comma-chart" && ++charts > 8)
            throw Error("A UI supports at most eight charts");
          const resourceAttributes: Record<string, string[]> = {
            src: ["img", "script"],
            href: ["link", "a"],
            rel: ["link"],
            alt: ["img"],
          };
          for (const [name, allowed] of Object.entries(resourceAttributes)) {
            if (node.hasAttribute(name) && !allowed.includes(node.localName))
              throw Error("Unsupported resource attribute");
          }
          if (node.localName === "a") {
            const url = new URL(node.getAttribute("href") ?? "");
            if (url.protocol !== "https:" || url.username || url.password)
              throw Error("Links require an HTTPS URL without credentials");
            if (node.querySelector("a,button,input,select"))
              throw Error("A linked item cannot contain other interactive controls");
          }
          if (["img", "link", "script"].includes(node.localName)) {
            const address = node.getAttribute(
              node.localName === "link" ? "href" : "src"
            );
            const url = new URL(address ?? "");
            if (url.protocol !== "https:" || url.username || url.password)
              throw Error("Resource URLs must use HTTPS without credentials");
            if (node.localName === "img" && !node.hasAttribute("alt"))
              throw Error("Images require alt text");
            if (node.localName === "link" && node.getAttribute("rel") !== "stylesheet")
              throw Error("Only stylesheet links are supported");
            if (node.localName === "script" && node.childNodes.length)
              throw Error(
                "Inline script elements are unavailable; use the script field"
              );
          }
          const element = document.createElement(
            node.localName === "comma-chart"
              ? "figure"
              : node.localName === "comma-icon"
                ? "span"
                : node.localName
          );
          if (node.localName === "img" || node.localName === "link") {
            element.setAttribute("crossorigin", "anonymous");
            element.setAttribute("referrerpolicy", "no-referrer");
          }
          for (const attribute of node.attributes) {
            if (!attributes.has(attribute.name) || attribute.value.length > 4000)
              throw Error("Unsupported UI attribute");
            if (
              attribute.name === "class" &&
              attribute.value
                .split(/\s+/)
                .some((value) => value && !/^[a-zA-Z_][a-zA-Z0-9_-]{0,63}$/.test(value))
            )
              throw Error("Invalid CSS class name");
            if (
              attribute.name === "type" &&
              !["button", "text", "number", "range", "checkbox"].includes(
                attribute.value
              )
            )
              throw Error("Unsupported input type");
            if (attribute.name === "id") {
              if (
                !/^[a-zA-Z][\w-]{0,63}$/.test(attribute.value) ||
                ids.has(attribute.value)
              )
                throw Error("Invalid or duplicate element id");
              ids.set(attribute.value, element);
            }
            element.setAttribute(attribute.name, attribute.value);
          }
          if (node.localName === "script") {
            externalScripts.push(node.getAttribute("src")!);
            return document.createTextNode("");
          }
          if (node.localName === "comma-icon") {
            const name = node.getAttribute("name");
            if (
              !name ||
              ![
                "clock",
                "check",
                "info",
                "sun",
                "moon",
                "cloud",
                "partly-cloudy",
                "rain",
                "snow",
                "train",
              ].includes(name) ||
              typeof icons?.[name] !== "string"
            )
              throw Error("Unsupported Comma icon");
            element.setAttribute("data-comma-icon", name);
            if (!element.hasAttribute("aria-label"))
              element.setAttribute("aria-hidden", "true");
            else element.setAttribute("role", "img");
            const icon = document.createElement("template");
            // nosem: javascript.browser.security.insecure-document-method, javascript.browser.security.insecure-innerhtml -- markup of the app's own icon set, chosen by an allowlisted name
            icon.innerHTML = icons[name];
            element.append(icon.content.cloneNode(true));
          }
          if (node.localName === "comma-chart") {
            element.classList.add("comma-chart");
            element.setAttribute("role", "img");
          }
          for (const child of node.childNodes)
            element.append(construct(child, depth + 1));
          if (element.localName === "button") element.setAttribute("type", "button");
          return element;
        };
        for (const node of template.content.childNodes)
          content.append(construct(node, 0));
        if (countNodes(content) > 500) throw Error("UI tree exceeds its node budget");
        for (const node of content.childNodes) validateDepth(node, 0);
        // Content the html leaves outside a card shell gets one, so a chart, a
        // list, a table or a control never sits bare beside cards. A run of
        // neighbours shares one shell. Headings and small print with no content
        // beside them stay as they are: labels and source lines between cards.
        // eslint-disable-next-line unicorn/consistent-function-scoping -- This helper must travel with the serialized iframe bootstrap.
        const blank = (node: Node) =>
          node.nodeType === Node.TEXT_NODE && !node.textContent?.trim();
        const role = (node: ChildNode): "frame" | "layout" | "quiet" | "content" => {
          if (!(node instanceof HTMLElement)) return "content";
          if (node.localName === "link") return "quiet";
          if (node.localName === "section" || node.localName === "div") {
            // A card shell, or an empty element a card will fill.
            if (node.classList.contains("card") || [...node.childNodes].every(blank))
              return "frame";
            // An element that lays cards out holds them; anything else is content.
            return [...node.querySelectorAll("section,div")].some(
              (inner) =>
                inner.classList.contains("card") || [...inner.childNodes].every(blank)
            )
              ? "layout"
              : "content";
          }
          return ["h2", "h3", "small"].includes(node.localName) ||
            ["muted", "sub", "widget-meta", "widget-title"].some((name) =>
              node.classList.contains(name)
            )
            ? "quiet"
            : "content";
        };
        const surface = (parent: Element) => {
          let run: ChildNode[] = [];
          const close = () => {
            if (run.some((node) => !blank(node) && role(node) === "content")) {
              const shell = document.createElement("section");
              shell.className = "card comma-surface";
              run[0]!.before(shell);
              shell.append(...run);
            }
            run = [];
          };
          // A copy: closing a run moves its nodes out of this list.
          for (const node of Array.from(parent.childNodes)) {
            const kind = blank(node) ? "quiet" : role(node);
            if (kind === "frame" || kind === "layout") {
              close();
              if (kind === "layout") surface(node as Element);
            } else run.push(node);
          }
          close();
        };
        surface(content);
        applyTheme(theme);
        if (payload.script.trim() || externalScripts.length) {
          // The script's top-level declarations exist before the first line
          // here runs. postMessage is declared here, so a script that declares
          // it too does not parse and fails as a script. Otherwise its
          // postMessage would take the place of the Worker's own, and the host
          // would never hear that the Worker runs.
          const source = `const __name = (fn) => fn, postMessage = globalThis.postMessage.bind(globalThis); (${workerSource})(${JSON.stringify(externalScripts)},${JSON.stringify(payload.data ?? {})},${JSON.stringify(state ?? {})});\n${payload.script}\n`;
          const url = URL.createObjectURL(
            new Blob([source], { type: "text/javascript" })
          );
          worker = new Worker(url);
          URL.revokeObjectURL(url);
          worker.addEventListener("error", (event) =>
            stop(
              event.message ? `UI script failed: ${event.message}` : "UI script failed"
            )
          );
          // An update to one part that fails shows a note in that part's place,
          // so the rest of the widget stays. The host learns each reason once.
          const parts = new Set(["text", "table", "value", "visible", "chart", "card"]);
          const notes = new Map<HTMLElement, HTMLElement>();
          const textless = new Set(
            "input select option progress figure img br table thead tbody tr ul".split(
              " "
            )
          );
          const reported = new Set<string>();
          const partFailed = () =>
            typeof copy?.partFailed === "string" &&
            copy.partFailed.length > 0 &&
            copy.partFailed.length <= 120
              ? copy.partFailed
              : "This part couldn’t be shown";
          // A failure can sit inside the part or beside it. Only the latter
          // needs a separate removal entry in notes.
          const failureLabels = new WeakMap<HTMLElement, Text>();
          bindLocale(() => {
            for (const part of ids.values()) {
              const label = failureLabels.get(part);
              if (label?.isConnected) label.data = partFailed();
            }
          });
          const failPart = (element: HTMLElement | undefined, reason: string) => {
            if (!reported.has(reason) && reported.size < 8) {
              reported.add(reason);
              send({ type: "part-error", reason: reason.slice(0, 200) });
            }
            if (!element || !content.contains(element) || notes.has(element)) return;
            const note = document.createElement("p");
            note.className = "comma-part-failed";
            note.setAttribute("role", "note");
            if (typeof icons?.info === "string") {
              const icon = document.createElement("span");
              icon.setAttribute("data-comma-icon", "info");
              icon.setAttribute("aria-hidden", "true");
              const markup = document.createElement("template");
              // nosem: javascript.browser.security.insecure-document-method, javascript.browser.security.insecure-innerhtml -- markup of the app's own icon set, a fixed name
              markup.innerHTML = icons.info;
              icon.append(markup.content.cloneNode(true));
              note.append(icon);
            }
            const label = document.createTextNode(partFailed());
            failureLabels.set(element, label);
            note.append(label);
            // Elements that hold no text keep their place hidden, the note beside
            // them (beside its table for a table's rows).
            if (textless.has(element.localName)) {
              element.hidden = true;
              (element.closest("table") ?? element).after(note);
              notes.set(element, note);
            } else {
              const fragment = document.createDocumentFragment();
              fragment.append(note);
              replaceContent(element, fragment);
            }
          };
          // Applies one SDK change. An invalid change to a part fails that part;
          // any other invalid change throws and stops the widget.
          const apply = (message: MessageEvent["data"]) => {
            if (!message || typeof message !== "object")
              throw Error("Unsupported UI operation");
            const element = ids.get(message.id);
            if (!parts.has(message.type)) return applyOther(message);
            // A later update to a part takes the notes of it and of what it holds.
            for (const [failed, note] of notes) {
              if (!element?.contains(failed)) continue;
              note.remove();
              notes.delete(failed);
              failed.hidden = false;
            }
            try {
              applyPart(message, element);
            } catch (error) {
              if ((error as { budget?: boolean }).budget) throw error;
              failPart(
                element,
                error instanceof Error ? error.message : "Invalid UI update"
              );
            }
          };
          const applyPart = (
            message: MessageEvent["data"],
            element: HTMLElement | undefined
          ) => {
            switch (message.type) {
              case "text":
                if (
                  !element ||
                  typeof message.value !== "string" ||
                  message.value.length > 4000
                )
                  throw Error("Invalid text update");
                if (["table", "thead", "tbody", "tr"].includes(element.localName))
                  throw Error(
                    "comma.text accepts plain text, not table rows. Use comma.table on a table element."
                  );
                {
                  const fragment = document.createDocumentFragment();
                  fragment.append(document.createTextNode(message.value));
                  replaceContent(element, fragment);
                }
                break;
              case "table": {
                const value = message.value;
                if (
                  !(element instanceof HTMLTableElement) ||
                  !value ||
                  !Array.isArray(value.columns) ||
                  value.columns.length < 1 ||
                  value.columns.length > 6 ||
                  !value.columns.every(
                    (column: unknown) =>
                      typeof column === "string" &&
                      column.length > 0 &&
                      column.length <= 80
                  ) ||
                  !Array.isArray(value.rows) ||
                  value.rows.length > 24 ||
                  !value.rows.every(
                    (row: unknown) =>
                      Array.isArray(row) &&
                      row.length === value.columns.length &&
                      row.every(
                        (cell: unknown) =>
                          cell === null ||
                          typeof cell === "boolean" ||
                          (typeof cell === "number" && Number.isFinite(cell)) ||
                          (typeof cell === "string" && cell.length <= 500)
                      )
                  )
                )
                  throw Error(
                    "Invalid table data. Use up to 6 column labels and 24 rows of plain values."
                  );
                const fragment = document.createDocumentFragment();
                const head = document.createElement("thead");
                const heading = document.createElement("tr");
                element.setAttribute("role", "table");
                head.setAttribute("role", "rowgroup");
                heading.setAttribute("role", "row");
                for (const column of value.columns) {
                  const cell = document.createElement("th");
                  cell.scope = "col";
                  cell.setAttribute("role", "columnheader");
                  cell.textContent = column;
                  heading.append(cell);
                }
                head.append(heading);
                fragment.append(head);
                const body = document.createElement("tbody");
                body.setAttribute("role", "rowgroup");
                for (const row of value.rows) {
                  const line = document.createElement("tr");
                  line.setAttribute("role", "row");
                  row.forEach((text: unknown, index: number) => {
                    const cell = document.createElement("td");
                    cell.setAttribute("role", "cell");
                    cell.dataset.commaLabel = value.columns[index];
                    cell.textContent = text === null ? "—" : String(text);
                    line.append(cell);
                  });
                  body.append(line);
                }
                fragment.append(body);
                replaceContent(element, fragment);
                element.classList.add("comma-data-table");
                break;
              }
              case "value":
                if (
                  !(
                    element instanceof HTMLInputElement ||
                    element instanceof HTMLSelectElement ||
                    element instanceof HTMLProgressElement
                  ) ||
                  typeof message.value !== "string" ||
                  message.value.length > 4000
                )
                  throw Error("Invalid value update");
                element.setAttribute("value", message.value);
                if (!(element instanceof HTMLProgressElement))
                  element.value = message.value;
                break;
              case "visible":
                if (!element || typeof message.value !== "boolean")
                  throw Error("Invalid visibility update");
                element.hidden = !message.value;
                break;
              case "chart": {
                const chart = message.value;
                // eslint-disable-next-line unicorn/consistent-function-scoping -- This helper must travel with the serialized iframe bootstrap.
                const numbers = (values: unknown, length: number) =>
                  Array.isArray(values) &&
                  values.length === length &&
                  values.every((v) => typeof v === "number" && Number.isFinite(v));
                // One series as `values`, or up to four named ones as `series`.
                const series: Array<{ name: string; values: number[] }> | undefined =
                  chart && Array.isArray(chart.series)
                    ? chart.series
                    : chart && Array.isArray(chart.values)
                      ? [{ name: "", values: chart.values }]
                      : undefined;
                if (
                  !element?.classList.contains("comma-chart") ||
                  !chart ||
                  !["bar", "line"].includes(chart.type) ||
                  !Array.isArray(chart.labels) ||
                  chart.labels.length === 0 ||
                  chart.labels.length > 64 ||
                  chart.labels.some(
                    (v: unknown) => typeof v !== "string" || v.length > 80
                  ) ||
                  !series ||
                  series.length === 0 ||
                  series.length > 4 ||
                  series.some(
                    (item: unknown) =>
                      !item ||
                      typeof item !== "object" ||
                      typeof (item as { name?: unknown }).name !== "string" ||
                      (item as { name: string }).name.length > 80 ||
                      !numbers(
                        (item as { values?: unknown }).values,
                        chart.labels.length
                      )
                  ) ||
                  (series.length > 1 && series.some((item) => !item.name.trim()))
                )
                  throw Error("Invalid chart data");
                replaceContent(
                  element,
                  cardsFor().chart(
                    {
                      type: chart.type,
                      labels: chart.labels,
                      series: series.map((item) => ({
                        name: item.name,
                        values: item.values,
                      })),
                    },
                    element
                  )
                );
                element.setAttribute(
                  "aria-label",
                  series
                    .map(
                      (item) =>
                        `${item.name ? `${item.name}: ` : ""}${chart.labels
                          .map(
                            (label: string, index: number) =>
                              `${label}: ${item.values[index]}`
                          )
                          .join(", ")}`
                    )
                    .join("; ")
                    .slice(0, 4000)
                );
                break;
              }
              case "card":
                if (!element)
                  throw Error("comma.card needs the id of an element in html");
                replaceContent(
                  element,
                  cardsFor().mount(
                    element,
                    {
                      kind: message.kind,
                      data: message.value,
                      variant: message.variant,
                    },
                    message.id
                  )
                );
                break;
            }
          };
          // Each challenge is issued after the previous response. A blocked Worker
          // cannot read the next random challenge from its event queue. The
          // challenges begin when the Worker says it runs: until then no script
          // runs, and how long the browser takes to start the thread is not the
          // script's time.
          let watching = false;
          const watch = () => {
            if (watching) return;
            watching = true;
            timers.push(
              window.setInterval(() => {
                if (pendingPing) {
                  if (performance.now() - pingAt > 1500) stop("UI script timed out");
                  return;
                }
                pendingPing = Array.from(
                  crypto.getRandomValues(new Uint32Array(4))
                ).join("-");
                pingAt = performance.now();
                worker?.postMessage({ type: "ping", value: pendingPing });
              }, 250)
            );
          };
          const applyOther = (message: MessageEvent["data"]) => {
            switch (message.type) {
              case "started":
                watch();
                break;
              case "pong":
                if (message.value === pendingPing) pendingPing = undefined;
                break;
              case "save":
                send({ type: "save", value: message.value });
                break;
              case "request":
                if (typeof message.value !== "string" || message.value.length > 4000)
                  throw Error("Invalid follow-up request");
                send({ type: "request", value: message.value });
                break;
              case "timer":
                if (
                  timers.length >= 8 ||
                  !Number.isInteger(message.id) ||
                  !Number.isFinite(message.ms) ||
                  message.ms < 1000 ||
                  message.ms > 86400000
                )
                  throw Error("Invalid timer");
                timers.push(
                  window.setInterval(
                    () => worker?.postMessage({ type: "tick", id: message.id }),
                    message.ms
                  )
                );
                break;
              default:
                throw Error("Unsupported UI operation");
            }
          };
          worker.addEventListener("message", (event: MessageEvent) => {
            if (stopped) return;
            try {
              if (performance.now() - windowStart > 1000) {
                count = 0;
                windowStart = performance.now();
              }
              if (++count > 60) throw Error("UI update rate exceeded");
              const message = event.data;
              if (
                !message ||
                typeof message !== "object" ||
                messageEncoder.encode(JSON.stringify(message)).length > 32768
              )
                throw Error("UI message budget exceeded");
              // A batch is one Worker task's SDK calls. It counts as one update.
              const updates: unknown =
                message.type === "batch" ? message.ops : [message];
              if (!Array.isArray(updates) || updates.length > 500)
                throw Error("UI message budget exceeded");
              for (const update of updates) apply(update);
            } catch (error) {
              stop(error instanceof Error ? error.message : "Invalid UI update");
            }
          });
          for (const eventName of ["click", "input", "change"] as const)
            onDocument(eventName, (event) => {
              if (stopped || !(event.target instanceof Element)) return;
              const value = {
                value: (event.target as HTMLInputElement).value ?? "",
                checked: (event.target as HTMLInputElement).checked ?? false,
              };
              // Mirror DOM bubbling through authored IDs, including when the
              // physical target is a nested label or a trusted SVG icon.
              for (
                let target: Element | null = event.target;
                target && content.contains(target);
                target = target.parentElement
              ) {
                if (ids.get(target.id) !== target) continue;
                worker?.postMessage({
                  type: "event",
                  id: target.id,
                  event: eventName,
                  value,
                });
              }
            });
        }
      }
      let height = 0;
      const reportHeight = () => {
        if (stopped) return;
        const bodyStyle = getComputedStyle(document.body);
        const naturalHeight =
          content.getBoundingClientRect().height +
          Number.parseFloat(bodyStyle.paddingTop) +
          Number.parseFloat(bodyStyle.paddingBottom);
        const next = Math.min(12000, Math.max(60, Math.ceil(naturalHeight)));
        if (next !== height) {
          height = next;
          send({ type: "height", value: height });
        }
      };
      reportHeight();
      onWindow("resize", reportHeight);
      if (typeof ResizeObserver === "function") {
        resizeObserver = new ResizeObserver(reportHeight);
        resizeObserver.observe(content);
      } else {
        mutationObserver = new MutationObserver(reportHeight);
        mutationObserver.observe(content, {
          childList: true,
          characterData: true,
          subtree: true,
          attributes: true,
        });
      }
      send({ type: "ready" });
      // For a host that keeps a picture of the UI: once its images and its entrance
      // have finished, or have had four seconds to.
      const settle = async () => {
        const images = [...content.querySelectorAll("img")].map((image) => {
          image.loading = "eager";
          if (image.getAttribute("src") && image.complete) return undefined;
          return new Promise<void>((resolve) => {
            image.addEventListener("load", () => resolve(), { once: true });
            image.addEventListener("error", () => resolve(), { once: true });
          });
        });
        const entrance = (document.getAnimations?.() ?? [])
          .filter((animation) =>
            Number.isFinite(Number(animation.effect?.getComputedTiming().endTime))
          )
          .map((animation) => animation.finished.catch(() => {}));
        await Promise.race([
          Promise.all([...images, ...entrance]),
          new Promise((resolve) => setTimeout(resolve, 4000)),
        ]);
        // An image that just loaded grew the content before its observer ran.
        reportHeight();
        if (!stopped) send({ type: "settled" });
      };
      if (picture === true) void settle();
    } catch (error) {
      stop(error instanceof Error ? error.message : "UI could not start");
    }
    if (stopped) return;
    const onPortMessage = (event: MessageEvent) => {
      if (event.data?.type === "stop") stop("UI stopped");
      if (event.data?.type === "state") {
        worker?.postMessage(event.data);
        onViewState?.(event.data.value);
      }
      if (
        event.data?.type === "locale" &&
        typeof event.data.locale === "string" &&
        event.data.copy &&
        typeof event.data.copy === "object"
      ) {
        locale = event.data.locale.slice(0, 35);
        copy = event.data.copy;
        cards?.receiveLocale(locale, copy);
        for (const refresh of localeBindings) refresh();
      }
      if (event.data?.type === "theme") {
        applyTheme(event.data.theme);
        applyTokens(event.data.tokens);
      }
      if (event.data?.type === "brand-icons") cards?.receiveIcons(event.data.icons);
      if (event.data?.type === "map-snapshot")
        cards?.receiveMapSnapshot(event.data.id, event.data.src);
      if (event.data?.type === "card-state") {
        cardProgress = event.data.value;
        cards?.receiveState(cardProgress);
      }
    };
    port.addEventListener("message", onPortMessage);
    cleanups.push(() => port.removeEventListener?.("message", onPortMessage));
    port.start();
  };
  onWindow("message", onInitial);
  parent.postMessage({ type: "comma-ui:ready" }, "*");
  return () => {
    initialized = true;
    teardown();
  };
}

export function dynamicUiDocument() {
  // Authored html stands on the design system's tokens, as the card templates
  // do (cardTokenDefaults gives every token a value; a host may resolve its
  // own). A card shell, a button or a progress bar the Agent writes is the
  // same surface and control a template draws.
  const css = `
:root{color-scheme:light}*{box-sizing:border-box;min-width:0}html{overflow:hidden;background:transparent}
img{max-width:100%;height:auto}body{margin:0;padding:2px 2px 4px;background:transparent;color:var(--color-text-secondary);font-family:var(--comma-font,system-ui);font-size:var(--text-sm);line-height:var(--text-sm--line-height);font-weight:var(--font-weight-regular);overflow-wrap:anywhere;-webkit-font-smoothing:antialiased}
h2,h3,p,figure{margin:0}.comma-part-failed{display:flex;align-items:center;gap:var(--spacing-sm);font-size:var(--text-xs);line-height:var(--text-xs--line-height);color:var(--color-text-tertiary)}.comma-part-failed [data-comma-icon]{width:var(--spacing-xl);height:var(--spacing-xl)}
h2,.widget-title{font-size:var(--text-sm);line-height:var(--text-sm--line-height);font-weight:var(--font-weight-medium);color:var(--color-text-secondary)}h3{font-size:var(--text-sm);line-height:var(--text-sm--line-height);font-weight:var(--font-weight-semibold);color:var(--color-text-primary)}strong{font-weight:var(--font-weight-semibold);color:var(--color-text-primary)}
small,.sub,.widget-meta{font-size:var(--text-xs);line-height:var(--text-xs--line-height);color:var(--color-text-tertiary)}.widget-meta{font-variant-numeric:tabular-nums}.muted{color:var(--color-text-tertiary)}
.stack{display:flex;flex-direction:column;gap:var(--spacing-md)}.row,.widget-footer{display:flex;flex-wrap:wrap;align-items:center;gap:var(--spacing-md)}.widget-head{display:flex;flex-wrap:wrap;align-items:center;justify-content:space-between;gap:var(--spacing-xxs) var(--spacing-sm)}
.grid,.widget-grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(min(100%,var(--spacing-11xl)),1fr));gap:var(--spacing-lg)}.span-2{grid-column:span 2}
.grid:has(>*>.wc-card),.widget-grid:has(>*>.wc-card){grid-template-columns:repeat(auto-fit,minmax(min(100%,calc(var(--spacing-10xl) * 2)),1fr))}
.metric,.hero{color:var(--color-text-primary);font-size:var(--text-title-2);line-height:var(--text-title-2--line-height);letter-spacing:var(--text-title-2--letter-spacing);font-weight:var(--font-weight-semibold);font-variant-numeric:tabular-nums}.unit{margin-inline-start:var(--spacing-xxs);font-size:var(--text-sm);line-height:var(--text-sm--line-height);font-weight:var(--font-weight-medium);color:var(--color-text-tertiary);letter-spacing:normal}
.grow{flex:1}.widget-head [data-comma-icon]{width:var(--spacing-xl);height:var(--spacing-xl)}.widget-title{overflow:hidden;text-overflow:ellipsis;white-space:nowrap}.widget-head .widget-meta{margin-inline-start:auto}.widget-body{display:flex;flex-direction:column;gap:var(--spacing-md);flex:1}.widget-footer{margin-block-start:auto;padding-block-start:var(--spacing-xs)}
.card{display:flex;flex-direction:column;gap:var(--spacing-lg);height:100%;padding:var(--spacing-xl);border-radius:var(--radius-2xl);background:var(--color-bg-popup-secondary);box-shadow:0 0 0 var(--border-width-default) var(--color-border-primary),var(--shadow-sm)}
.divider{border:0;border-top:var(--border-width-default) solid var(--color-border-secondary);margin-block:var(--spacing-md)}.list-item{display:flex;align-items:center;gap:var(--spacing-md);padding-block:var(--spacing-md)}.list-item.stack{align-items:stretch}.list-item+.list-item{border-top:var(--border-width-default) solid var(--color-border-secondary)}.list-item:first-child{padding-block-start:0}.list-item:last-child{padding-block-end:0}
.badge{display:inline-block;padding:var(--spacing-xxs) var(--spacing-md);border-radius:999px;background:var(--color-utility-gray-50);box-shadow:inset 0 0 0 var(--border-width-default) var(--color-utility-gray-200);color:var(--color-utility-gray-700);font-size:var(--text-xs);line-height:var(--text-xs--line-height);font-weight:var(--font-weight-medium);white-space:nowrap}
.success{color:var(--color-text-success-primary)}.danger{color:var(--color-text-error-primary)}.badge.success{background:var(--color-utility-success-50);box-shadow:inset 0 0 0 var(--border-width-default) var(--color-utility-success-200);color:var(--color-utility-success-700)}.badge.danger{background:var(--color-utility-error-50);box-shadow:inset 0 0 0 var(--border-width-default) var(--color-utility-error-200);color:var(--color-utility-error-700)}.badge.primary{background:var(--color-utility-brand-50);box-shadow:inset 0 0 0 var(--border-width-default) var(--color-utility-brand-200);color:var(--color-utility-brand-700)}
button,input,select{font:inherit;color:inherit;max-width:100%}
button,select,input:not([type=checkbox],[type=range]){min-height:calc(var(--spacing-4xl) + var(--spacing-xs));padding:var(--spacing-xs) var(--spacing-lg);border:var(--border-width-default) solid var(--color-button-secondary-border);border-radius:var(--radius-md);background:var(--color-button-secondary-bg);box-shadow:var(--shadow-xs);color:var(--color-button-secondary-fg)}
select{appearance:none;-webkit-appearance:none;cursor:pointer;padding-inline-end:calc(var(--spacing-3xl) + var(--spacing-md));background-image:linear-gradient(45deg,transparent calc(50% - 1.1px),var(--color-fg-quaternary) calc(50% - 0.6px),var(--color-fg-quaternary) calc(50% + 0.6px),transparent calc(50% + 1.1px)),linear-gradient(135deg,transparent calc(50% - 1.1px),var(--color-fg-quaternary) calc(50% - 0.6px),var(--color-fg-quaternary) calc(50% + 0.6px),transparent calc(50% + 1.1px));background-position:right calc(var(--spacing-lg) + 4px) center,right var(--spacing-lg) center;background-size:5px 5px,5px 5px;background-repeat:no-repeat}:dir(rtl) select{background-position:left var(--spacing-lg) center,left calc(var(--spacing-lg) + 4px) center}
button{display:inline-flex;align-items:center;justify-content:center;gap:var(--spacing-xs);cursor:pointer;font-weight:var(--font-weight-medium);text-align:center;transition:transform var(--motion-duration-feedback-out) var(--motion-easing-smooth-out)}
button.primary{border-color:var(--color-button-primary-border);background:var(--color-button-primary-bg);color:var(--color-button-primary-fg)}@media(hover:hover) and (pointer:fine){button:hover,select:hover:not(:disabled){background-color:var(--color-bg-secondary);color:var(--color-text-primary)}button.primary:hover{background:var(--color-button-primary-bg-hover);color:var(--color-button-primary-fg)}}
button:disabled,input:disabled,select:disabled{opacity:var(--opacity-disabled);cursor:default}button:focus-visible,input[type=checkbox]:focus-visible,input[type=radio]:focus-visible,input[type=range]:focus-visible{outline:2px solid var(--color-bg-brand-solid);outline-offset:2px}select:focus-visible,input:not([type=checkbox],[type=radio],[type=range]):focus-visible{outline:2px solid transparent;outline-offset:2px;border-color:var(--color-bg-brand-solid);box-shadow:0 0 0 3px color-mix(in oklch,var(--color-bg-brand-solid) 20%,transparent),var(--shadow-xs)}
input[type=checkbox]{width:var(--spacing-xl);height:var(--spacing-xl);margin:var(--spacing-xs);accent-color:var(--color-bg-brand-solid)}input[type=range]{width:100%;min-height:calc(var(--spacing-4xl) + var(--spacing-xs));margin:0;accent-color:var(--color-bg-brand-solid)}
@media(pointer:coarse){button,select,input:not([type=checkbox]){min-height:calc(var(--spacing-5xl) + var(--spacing-xs))}.dv-stepper{gap:var(--spacing-md)}.dv-stepper>button{width:calc(var(--spacing-5xl) + var(--spacing-xs));height:calc(var(--spacing-5xl) + var(--spacing-xs))}input[type=checkbox]{margin:calc(var(--spacing-lg) + var(--spacing-xxs))}}
progress{display:block;width:100%;height:var(--spacing-sm);overflow:hidden;appearance:none;border:0;border-radius:999px;background:var(--color-bg-quaternary);accent-color:var(--color-bg-brand-solid)}progress::-webkit-progress-bar{border-radius:999px;background:var(--color-bg-quaternary)}progress::-webkit-progress-value{border-radius:999px;background:var(--color-bg-brand-solid)}
[data-comma-icon]{display:inline-flex;align-items:center;justify-content:center;width:var(--spacing-2xl);height:var(--spacing-2xl);flex:none;color:inherit}[data-comma-icon]>svg{width:100%;height:100%}[data-comma-icon].icon-lg{width:var(--spacing-4xl);height:var(--spacing-4xl)}[data-comma-icon].icon-hero{width:var(--spacing-6xl);height:var(--spacing-6xl)}
a{color:inherit;text-decoration:none;cursor:pointer;display:block;min-height:var(--spacing-5xl);border-radius:var(--radius-md)}a:hover{background:var(--color-bg-quaternary)}a:focus-visible{outline:2px solid var(--color-bg-brand-solid);outline-offset:2px}
.tone-warm{color:var(--color-fg-warning-primary)}.tone-cool{color:var(--color-fg-brand-primary)}.feature{display:flex;flex-wrap:wrap;align-items:center;gap:var(--spacing-xl);padding:var(--spacing-xl);border-radius:var(--radius-lg);background:var(--color-bg-secondary)}.compact-grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(min(100%,var(--spacing-8xl)),1fr));gap:var(--spacing-lg)}
.display{font-size:var(--text-display-lg);font-weight:300;line-height:1;letter-spacing:var(--text-display-lg--letter-spacing);font-variant-numeric:tabular-nums}.spread{display:flex;justify-content:space-between;align-items:center;gap:var(--spacing-xl)}.align-end{align-items:flex-end;text-align:end}.strip{display:flex;gap:var(--spacing-xs);justify-content:space-between;padding-block:var(--spacing-xl)}.strip>*{flex:1;min-width:0;align-items:center;text-align:center;font-variant-numeric:tabular-nums}.strip strong{white-space:nowrap}
.surface-night{background:linear-gradient(155deg,#232638,#39475f);box-shadow:none;color:var(--color-fg-white)}.surface-night .widget-title,.surface-night h2,.surface-night h3,.surface-night strong,.surface-night .metric,.surface-night .hero{color:inherit}.surface-night small,.surface-night .muted,.surface-night .widget-meta,.surface-night .sub,.surface-night .unit{color:var(--color-alpha-white-80)}
@media(max-width:420px){.strip{display:grid;grid-template-columns:repeat(4,minmax(0,1fr));row-gap:var(--spacing-xl)}}
@media(prefers-reduced-motion:reduce){.motion-enter,.motion-stagger>*{animation:none}button{transition:none}}
ul{margin:0;padding-inline-start:var(--spacing-xl)}ul:has(>.list-item){padding:0;list-style:none}
table{width:100%;border-collapse:collapse;font-variant-numeric:tabular-nums}th{font-size:var(--text-xs);line-height:var(--text-xs--line-height);font-weight:var(--font-weight-regular);color:var(--color-text-tertiary)}td,th{text-align:start;padding:var(--spacing-md) var(--spacing-sm);border-bottom:var(--border-width-default) solid var(--color-border-secondary)}tr>:first-child{padding-inline-start:0}tr>:last-child{padding-inline-end:0}tbody tr:last-child>*{border-bottom:0;padding-bottom:0}thead th{padding-top:0}
.comma-data-table td{vertical-align:top}.comma-data-table th{overflow-wrap:normal}
.comma-chart{container-type:inline-size;display:block;min-height:var(--spacing-9xl)}
.dv-surface{gap:var(--spacing-xl)}.dv-surface{padding:var(--spacing-2xl);border-radius:var(--radius-4xl);box-shadow:0 0 0 .5px var(--color-border-primary),var(--shadow-xs)}[data-comma-scheme=dark] .dv-surface{box-shadow:0 0 0 .5px var(--color-border-primary),var(--shadow-xs),inset 0 .5px 0 color-mix(in srgb,var(--color-text-primary) 6%,transparent)}.dv-surface>.dv-body{gap:var(--spacing-xl)}.dv-pill{border-radius:999px;box-shadow:none;border-color:color-mix(in srgb,var(--color-text-primary) 12%,transparent);background:transparent;color:var(--color-text-primary)}.dv-pill.primary{border-color:transparent;background:var(--color-text-primary);color:var(--color-bg-popup-secondary)}.dv-pill.ghost{border-color:transparent}
.warning{color:var(--color-fg-warning-primary)}.info{color:var(--color-utility-blue-700)}.badge.info{background:var(--color-utility-blue-50);box-shadow:inset 0 0 0 var(--border-width-default) var(--color-utility-blue-200);color:var(--color-utility-blue-700)}.badge.warning{background:var(--color-utility-warning-50);box-shadow:inset 0 0 0 var(--border-width-default) var(--color-utility-warning-200);color:var(--color-utility-warning-700)}
.dv-surface.dv-compact{padding:var(--spacing-xl);gap:var(--spacing-lg)}.dv-surface.dv-compact>.dv-body{gap:var(--spacing-lg)}.dv-head-lead{display:flex;gap:var(--spacing-md);min-width:0}.dv-head-icon{display:flex;align-items:center;height:var(--text-title-3--line-height);color:var(--color-text-tertiary)}.widget-head .dv-head-icon [data-comma-icon]{width:var(--spacing-2xl);height:var(--spacing-2xl)}
.dv-subcard{display:flex;flex-direction:column;min-width:0;padding:var(--spacing-lg) var(--spacing-md);border-radius:var(--radius-xl);background:color-mix(in srgb,var(--color-text-primary) 5%,transparent)}.dv-subcard>:only-child{flex:1}.dv-compact .dv-subcard{padding:var(--spacing-md)}.dv-subcard:has(>.dv-list:only-child){padding-block:var(--spacing-xs)}.dv-compact .dv-subcard:has(>.dv-list:only-child){padding-block:var(--spacing-xxs)}.dv-body>.dv-subcard,.dv-body>.dv-wells,.dv-body>.dv-wide>.dv-subcard,.dv-body>.dv-wide>.dv-wells{margin-inline:calc(var(--spacing-md) * -1)}
.dv-list{margin:0;padding:0;list-style:none}.dv-list>li:not([hidden])~li:not([hidden]){border-top:.5px solid color-mix(in srgb,var(--color-text-primary) 8%,transparent)}.dv-row{display:flex;align-items:flex-start;gap:var(--spacing-md);width:100%;min-width:0;padding-block:var(--spacing-md);text-align:start}.dv-compact .dv-row{padding-block:var(--spacing-sm)}button.dv-row{min-height:0;padding-inline:0;border:0;border-radius:0;box-shadow:none;background:transparent;color:inherit;font-weight:inherit;white-space:normal}.dv-row-lead{display:flex;align-items:center;flex:none;height:var(--text-sm--line-height);color:var(--color-text-tertiary)}.dv-row-lead [data-comma-icon],.dv-status[data-comma-icon],.widget-head .dv-status[data-comma-icon]{width:var(--spacing-xl);height:var(--spacing-xl)}.dv-row-dot{width:var(--spacing-sm);height:var(--spacing-sm);margin-inline:var(--spacing-xxs);border-radius:999px;background:currentColor}.dv-row-text{display:flex;flex-direction:column;flex:1;min-width:0}.dv-row-title{font-size:var(--text-sm);line-height:var(--text-sm--line-height);font-weight:var(--font-weight-medium);color:var(--color-text-primary)}.dv-compact .dv-row-title{display:-webkit-box;-webkit-box-orient:vertical;-webkit-line-clamp:1;overflow:hidden}.dv-row-text>small{color:var(--color-text-tertiary)}.dv-compact .dv-row-text>small{overflow:hidden;text-overflow:ellipsis;white-space:nowrap}.dv-plain .dv-row-title{font-weight:var(--font-weight-regular)}.dv-list{counter-reset:dv-step}.dv-list>li{counter-increment:dv-step}.dv-row-no{display:flex;align-items:center;justify-content:center;flex:none;width:var(--spacing-2xl);height:var(--spacing-2xl);border-radius:999px;background:color-mix(in srgb,var(--color-text-primary) 7%,transparent);font-size:var(--text-micro);line-height:var(--text-micro--line-height);font-weight:var(--font-weight-medium);font-variant-numeric:tabular-nums}.dv-row-no::before{content:counter(dv-step)}.dv-row-when{display:flex;align-items:center;flex:none;min-width:var(--spacing-5xl);height:var(--text-sm--line-height);color:var(--color-text-tertiary);font-variant-numeric:tabular-nums}.dv-row-bar{flex:none;align-self:stretch;width:3px;border-radius:999px}.dv-row-end{display:flex;align-items:center;flex:none;gap:var(--spacing-sm);height:var(--text-sm--line-height);color:var(--color-text-tertiary);font-variant-numeric:tabular-nums}
.dv-head{align-items:flex-start;flex-wrap:nowrap}.dv-head-side{flex-wrap:nowrap;flex-shrink:0;gap:var(--spacing-sm);height:var(--text-title-3--line-height)}.dv-status{color:var(--color-fg-quaternary)}.dv-faces{display:inline-flex;align-items:center;flex:none}.dv-face{display:flex;align-items:center;justify-content:center;flex:none;width:var(--spacing-2xl);height:var(--spacing-2xl);border-radius:999px;font-size:9px;line-height:1;font-style:normal;font-weight:var(--font-weight-semibold);white-space:nowrap;color:var(--color-fg-white)}.dv-pile>.dv-face{box-shadow:0 0 0 1.5px var(--color-bg-popup-secondary)}.dv-pile>.dv-face+.dv-face{margin-inline-start:calc(var(--spacing-xxs) * -1)}.dv-face-more{background:var(--color-bg-quaternary);color:var(--color-text-secondary)}.badge.dv-pill-status{display:inline-flex;align-items:center;gap:var(--spacing-xs)}.dv-pill-status [data-comma-icon]{width:.75rem;height:.75rem}.dv-foot{font-size:var(--text-xs);line-height:var(--text-xs--line-height);color:var(--color-text-quaternary)}
.dv-text{margin:0;white-space:pre-wrap}.dv-clamp{display:-webkit-box;-webkit-box-orient:vertical;overflow:hidden}.dv-strong{font-weight:var(--font-weight-medium);color:var(--color-text-primary)}.dv-text-title{font-size:var(--text-md);line-height:var(--text-md--line-height);font-weight:var(--font-weight-semibold);color:var(--color-text-primary)}.dv-bold{font-weight:var(--font-weight-semibold);color:var(--color-text-primary)}.dv-mono{font-family:ui-monospace,SFMono-Regular,Menlo,monospace;font-size:var(--text-xs)}
.dv-metric-foot{gap:var(--spacing-sm);padding-top:var(--spacing-xxs)}.dv-delta{border-radius:999px;padding-inline:var(--spacing-sm);font-size:var(--text-xs);line-height:var(--text-xs--line-height);font-weight:var(--font-weight-medium);font-variant-numeric:tabular-nums;background:color-mix(in srgb,currentColor 10%,transparent)}
.dv-with-badge:not(td){display:inline-flex;align-items:center;gap:var(--spacing-sm)}td.dv-with-badge>.badge{margin-inline-start:var(--spacing-sm)}.dv-kv strong{font-weight:var(--font-weight-medium);font-variant-numeric:tabular-nums}.dv-said>li{flex-direction:column;align-items:flex-start;gap:var(--spacing-xxs)}.dv-said strong{font-weight:var(--font-weight-regular)}
.dv-micro{font-size:var(--text-micro);line-height:var(--text-micro--line-height);color:var(--color-text-tertiary);font-variant-numeric:tabular-nums}.dv-label{font-size:var(--text-micro);line-height:var(--text-micro--line-height);font-weight:var(--font-weight-medium);letter-spacing:.025em;text-transform:uppercase;color:var(--color-text-tertiary)}.dv-tips{display:flex;align-items:baseline;justify-content:space-between;gap:var(--spacing-md)}.dv-tips>span{overflow:hidden;text-overflow:ellipsis;white-space:nowrap}.dv-tips-label{flex:1;text-align:center}
.dv-chart{display:flex;flex-direction:column;gap:var(--spacing-lg);min-height:0}.dv-chart-title{font-weight:var(--font-weight-medium)}.dv-chart-cap{display:flex;align-items:baseline;gap:var(--spacing-sm)}.dv-plot{display:flex;min-width:0;font-size:var(--text-micro);line-height:var(--text-micro--line-height);font-variant-numeric:tabular-nums}
.dv-y{position:relative;flex-shrink:0;max-width:35%;height:calc(var(--spacing-10xl) + var(--spacing-xl));text-align:end;color:var(--color-text-quaternary)}.dv-y-sizer{visibility:hidden;display:block;height:0;overflow:hidden;padding-inline-end:var(--spacing-sm);white-space:nowrap}.dv-band{position:absolute;inset:calc(var(--text-xs--line-height) + var(--spacing-xs)) 0 0 0}.dv-y .dv-band>span{position:absolute;right:var(--spacing-sm);transform:translateY(-50%);white-space:nowrap}
.dv-area{position:relative;flex:1;min-width:0}.dv-canvas{position:relative;height:calc(var(--spacing-10xl) + var(--spacing-xl))}.dv-inset{margin-inline-end:var(--spacing-md)}.dv-grid-line{position:absolute;inset-inline:0;border-top:.75px dashed color-mix(in srgb,var(--color-text-primary) 10%,transparent)}.dv-base{position:absolute;inset-inline:0;bottom:0;border-top:1px solid color-mix(in srgb,var(--color-text-primary) 10%,transparent)}
.dv-line{position:absolute;inset:0;width:100%;height:100%;overflow:visible}.dv-dot{position:absolute;width:1.125rem;height:1.125rem;transform:translate(-50%,-50%);border-radius:999px;background:color-mix(in srgb,var(--wc-point) 18%,transparent)}.dv-dot::after{content:"";position:absolute;inset:.3125rem;border-radius:999px;background:var(--wc-point);box-shadow:0 0 0 2px var(--color-bg-popup-secondary)}
.dv-bars{position:absolute;inset-block:0;display:flex;align-items:flex-end;justify-content:center;gap:var(--spacing-xxs)}.dv-bar{display:block;border-radius:999px;background:var(--color-text-primary)}.dv-bar-quiet{background:transparent;box-shadow:inset 0 0 0 1.25px color-mix(in srgb,var(--color-text-primary) 22%,transparent)}
.dv-mark{position:absolute;translate:0 -100%;padding-bottom:var(--spacing-sm);font-size:var(--text-xs);line-height:var(--text-xs--line-height);font-weight:var(--font-weight-semibold);color:var(--color-text-primary);white-space:nowrap}.dv-mark-under{translate:none;padding-block:var(--spacing-sm) 0}.dv-x{position:relative;height:var(--text-micro--line-height);margin-top:var(--spacing-sm);color:var(--color-text-tertiary)}.dv-x>span{position:absolute;top:0;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}.dv-x-grid{display:grid;align-items:start;gap:0 var(--spacing-xxs);margin-top:var(--spacing-sm);text-align:center;color:var(--color-text-tertiary)}.dv-x-grid>span{min-width:0;display:-webkit-box;-webkit-line-clamp:2;-webkit-box-orient:vertical;overflow:hidden;text-overflow:ellipsis}.dv-x-grid>span.dv-x-single{display:block;white-space:nowrap}.dv-dot-large::after{inset:var(--spacing-xs)}
.dv-micro-chart{display:flex;flex-direction:column;gap:var(--spacing-xs);min-width:0}.dv-micro-cap{align-items:baseline;gap:var(--spacing-md)}.dv-micro-cap>small:first-child{overflow:hidden;text-overflow:ellipsis;white-space:nowrap}.dv-spark{position:relative;height:var(--spacing-8xl)}.dv-spark-band{position:absolute;inset:.5625rem .375rem}.dv-drop{position:absolute;bottom:-.5625rem;border-inline-start:1px dashed color-mix(in srgb,var(--color-text-primary) 20%,transparent)}.dv-pills{display:grid}.dv-pills>div{display:flex;justify-content:center;gap:var(--spacing-xxs);height:100%}.dv-pills i{display:block;position:relative;height:100%;border-radius:999px}.dv-pills i>i{position:absolute;inset-inline:0;min-height:var(--spacing-xs)}.dv-dots{display:grid;justify-items:center;gap:var(--spacing-xs)}.dv-one{width:100%;aspect-ratio:1;border-radius:999px}.dv-one-on{outline:1.5px solid var(--wc-point);outline-offset:2px}.dv-dots+.dv-micro{padding-block-start:var(--spacing-xxs)}.dv-under{display:grid;text-align:center;white-space:nowrap}
.dv-gauge{display:flex;flex-direction:column;align-items:center;gap:var(--spacing-xs)}.dv-dial{position:relative}.dv-dial>svg{display:block}.dv-dial-said{position:absolute;inset:0 0 auto;display:flex;flex-direction:column;align-items:center;justify-content:center}.dv-dial-said>strong{font-weight:var(--font-weight-medium);letter-spacing:var(--text-title-2--letter-spacing);white-space:nowrap;font-variant-numeric:tabular-nums}.dv-dial-said>small{overflow:hidden;text-overflow:ellipsis;white-space:nowrap}.dv-dial-foot{inset:auto 0 0}.dv-dial-ends{position:absolute;inset:auto 0 0;padding-inline:8%}.dv-hot{color:var(--color-text-primary);font-weight:var(--font-weight-medium)}.dv-key::before{background:var(--wc-key)}
[data-type="30"]{font-size:var(--text-display-sm);line-height:var(--text-display-sm--line-height)}[data-type="24"]{font-size:var(--text-title-2);line-height:var(--text-title-2--line-height)}[data-type="20"]{font-size:var(--text-title-3);line-height:var(--text-title-3--line-height)}[data-type="15"]{font-size:var(--text-md);line-height:var(--text-md--line-height)}[data-type="14"]{font-size:var(--text-sm);line-height:var(--text-sm--line-height)}
.dv-toggle{gap:var(--spacing-md)}.dv-switch{appearance:none;-webkit-appearance:none;position:relative;flex-shrink:0;width:calc(var(--spacing-4xl) + var(--spacing-xs));height:var(--spacing-2xl);margin:0;border-radius:999px;background:var(--color-bg-quaternary);cursor:pointer;transition:background var(--motion-duration-state-change) var(--motion-easing-smooth-out)}.dv-switch::after{content:"";position:absolute;top:var(--spacing-xxs);left:var(--spacing-xxs);width:var(--spacing-xl);height:var(--spacing-xl);border-radius:999px;background:var(--color-bg-popup-secondary);box-shadow:var(--shadow-xs);transition:transform var(--motion-duration-state-change) var(--motion-easing-smooth-out)}.dv-switch:checked{background:var(--color-text-primary)}.dv-switch:checked::after{transform:translateX(var(--spacing-xl))}
.dv-link{min-height:var(--spacing-5xl)}.dv-head-text{display:flex;flex-direction:column;gap:var(--spacing-xxs);min-width:0}.dv-head-text>.widget-meta{margin-inline-start:0}.dv-title{font-size:var(--text-title-3);line-height:var(--text-title-3--line-height);letter-spacing:-0.01em;font-weight:var(--font-weight-semibold);color:var(--color-text-primary)}
.dv-region{min-width:0}.dv-body{gap:var(--spacing-lg)}.dv-tight{gap:var(--spacing-sm)}
.dv-grid{display:grid;gap:var(--spacing-lg) var(--spacing-xl)}.dv-metric-label{display:-webkit-box;-webkit-box-orient:vertical;-webkit-line-clamp:2;overflow:hidden;font-size:var(--text-sm);line-height:var(--text-sm--line-height);color:var(--color-text-tertiary)}.dv-even{justify-content:space-between}.dv-value>.unit{margin-inline-start:var(--spacing-xs);white-space:nowrap}.dv-metric{display:flex;flex-direction:column;gap:var(--spacing-xxs);min-width:0}.dv-value{color:var(--color-text-primary);letter-spacing:var(--text-title-2--letter-spacing);font-weight:var(--font-weight-semibold);font-variant-numeric:tabular-nums}
.dv-tight>progress{height:var(--spacing-xs);accent-color:var(--wc-fill)}.dv-tight>progress::-webkit-progress-value{background:var(--wc-fill)}.dv-bar-head{align-items:baseline;gap:var(--spacing-md)}.dv-bar-head>span{overflow:hidden;text-overflow:ellipsis;white-space:nowrap}.dv-bar-head>strong{flex:none;font-weight:var(--font-weight-medium)}.dv-segments{display:flex;gap:var(--spacing-xxs);height:.625rem;overflow:hidden;border-radius:999px}.dv-segments>i{min-width:var(--spacing-xs);border-radius:var(--spacing-xxs)}.dv-steps{display:flex;gap:var(--spacing-xs);height:var(--spacing-md)}.dv-steps>i{flex:1;overflow:hidden;border-radius:999px}.dv-steps>i>i{display:block;height:100%;border-radius:999px}.dv-shares{row-gap:var(--spacing-xxs)}.dv-shares strong{font-weight:var(--font-weight-medium)}
.dv-tabs{display:inline-flex;align-self:flex-start;flex-wrap:wrap;gap:var(--spacing-xxs);padding:var(--spacing-xxs);border-radius:999px;background:var(--color-bg-quaternary)}.dv-tabs>button{min-height:0;border:0;border-radius:999px;box-shadow:none;background:transparent;color:var(--color-text-tertiary);padding:var(--spacing-xs) var(--spacing-lg)}.dv-tabs>button[aria-selected=true]{background:var(--color-bg-popup-secondary);color:var(--color-text-primary);box-shadow:var(--shadow-xs)}
.dv-stepper-bar{display:flex;align-items:center;justify-content:space-between;gap:var(--spacing-md)}.dv-stepper-bar>strong{font-size:var(--text-md);font-weight:var(--font-weight-medium)}
.dv-stepper{flex-wrap:nowrap;gap:var(--spacing-xs)}.dv-stepper>button{width:var(--spacing-4xl);min-width:0;height:var(--spacing-4xl);min-height:0;padding:0;border:0;border-radius:999px;background:color-mix(in srgb,var(--color-text-primary) 6%,transparent);color:var(--color-text-primary)}.dv-stepper>button:last-child{background:var(--color-text-primary);color:var(--color-bg-popup-secondary)}.dv-stepper>button:disabled{opacity:.4}.dv-stepper>strong{font-size:var(--text-title-3);line-height:var(--text-title-3--line-height)}.dv-stepper>strong{min-width:var(--spacing-6xl);text-align:center;font-variant-numeric:tabular-nums}
.dv-tabs>button[aria-checked=true]{background:var(--color-bg-popup-secondary);color:var(--color-text-primary);box-shadow:var(--shadow-xs)}
.dv-diff{white-space:pre-wrap;line-height:1.5rem;color:var(--color-text-secondary)}.dv-diff ins{text-decoration:none;color:var(--color-text-primary);background:color-mix(in srgb,var(--color-fg-success-primary) 13%,transparent);border-radius:var(--radius-xs);box-decoration-break:clone}.dv-diff del{color:color-mix(in srgb,var(--color-text-error-primary) 72%,var(--color-text-tertiary));background:color-mix(in srgb,var(--color-fg-error-primary) 8%,transparent);border-radius:var(--radius-xs);box-decoration-break:clone}
.dv-legend{display:flex;flex-wrap:wrap;gap:var(--spacing-xs) var(--spacing-lg)}.dv-legend>small{display:inline-flex;align-items:center;gap:var(--spacing-xs)}.dv-legend>small::before{content:"";width:var(--spacing-sm);height:var(--spacing-sm);border-radius:999px}.dv-del-dot::before{background:var(--color-fg-error-primary)}.dv-add-dot::before{background:var(--color-fg-success-primary)}
.dv-lanes{--wc-lane-x:calc(var(--spacing-9xl) + var(--spacing-md));position:relative;display:flex;flex-direction:column;gap:var(--spacing-md)}.dv-rule{position:absolute;inset-block:0;width:.5px;background:color-mix(in srgb,var(--color-text-primary) 10%,transparent)}.dv-band-on{position:absolute;inset-block:calc(var(--spacing-xs) * -1);border-radius:var(--radius-xs);background:color-mix(in srgb,var(--wc-accent) 10%,transparent)}.dv-lane-on{color:var(--color-text-primary);font-weight:var(--font-weight-medium)}.dv-lanes.dv-unlabelled{--wc-lane-x:0px}.dv-lanes.dv-unlabelled>.dv-range{grid-template-columns:minmax(0,1fr)}.dv-ticks{--wc-lane-x:calc(var(--spacing-9xl) + var(--spacing-md));position:relative;height:var(--text-xs--line-height)}.dv-ticks.dv-unlabelled{--wc-lane-x:0px}.dv-ticks>small{position:absolute;top:0;white-space:nowrap}
.dv-range{position:relative;display:grid;grid-template-columns:minmax(0,var(--spacing-9xl)) minmax(0,1fr);align-items:center;gap:var(--spacing-md)}.dv-ticks{font-variant-numeric:tabular-nums}.dv-track{position:relative;height:var(--spacing-lg);border-radius:999px;background:color-mix(in srgb,var(--color-text-primary) 5%,transparent)}.dv-fill{position:absolute;inset-block:0;min-width:var(--spacing-lg);border-radius:999px;background:color-mix(in srgb,var(--color-text-primary) 86%,transparent)}[data-comma-scheme=dark] .dv-fill{background:color-mix(in srgb,var(--color-text-primary) 80%,transparent)}.dv-fill.brand{background:var(--wc-accent)}.dv-fill.info{background:var(--color-blue-500)}
:root{--wc-accent:color-mix(in srgb,var(--color-fg-error-primary) 60%,var(--color-fg-warning-primary))}.dv-fill.success{background:var(--color-fg-success-primary)}.dv-fill.warning{background:var(--color-fg-warning-primary)}.dv-fill.error{background:var(--color-fg-error-primary)}
.dv-svg{display:block;width:100%;height:auto;max-height:calc(var(--spacing-11xl) * 2);overflow:visible;font-variant-numeric:tabular-nums}
.dv-disclosure{justify-content:space-between;width:100%;min-height:0;border:0;box-shadow:none;background:transparent;padding-inline:0;color:var(--color-text-primary)}
@media(max-width:420px){.span-2{grid-column:1/-1}.comma-data-table,.comma-data-table tbody{display:block}.comma-data-table thead{position:absolute;width:1px;height:1px;clip-path:inset(50%);overflow:hidden;white-space:nowrap}.comma-data-table tr{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:var(--spacing-md);padding:var(--spacing-xl) 0;border-bottom:var(--border-width-default) solid var(--color-border-secondary)}.comma-data-table td{display:flex;flex-direction:column;padding:0;border:0}.comma-data-table td:first-child{grid-column:1/-1;font-weight:var(--font-weight-semibold)}.comma-data-table td:not(:first-child)::before{content:attr(data-comma-label);font-size:var(--text-xs);line-height:var(--text-xs--line-height);color:var(--color-text-tertiary)}}[hidden]{display:none!important}
`;
  return `<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><style>${cardTokenDefaults}${css}${cardCss}</style></head><body><script>const __name = (fn) => fn; (${runtimeBootstrap.toString()})(${JSON.stringify(workerBootstrap.toString())}, ${cardEngine.toString()}, ${dynamicUiLevel}, ${viewDrawing.toString()})</script></body></html>`;
}
