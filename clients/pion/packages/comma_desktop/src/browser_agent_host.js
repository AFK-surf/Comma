// The agent's commands in a sidebar tab's top document (browser_agent.pion, browser_agent_actions.pion): spliced into
// its preload after page.js (`A`) and cursor.js (`C`), both private to it, with `N` (the tab's nonce), `tell` and
// `listen`. `run(nonce, req, op, opts)` answers `{req, result}` once, an action's promise awaited. What the agent does
// is input of the page's own (events it dispatches: never trusted); while it does it `synthetic` is held, so only a
// person's trusted press, key or wheel during the agent's presence (in the page or a same-origin frame) tells the host
// `takeover`. A command asked of another document (`expectDoc`) does nothing; one let go of (`abort`, a takeover,
// presence off) or past its time (`budgetMs` from its start, `deadlineEpochMs` counting its time in the queue) sends
// no input. Taken, the page refuses every command of the host's control generation (`controlGen`) or older: only one
// sent after the tab was handed back runs.
const APPLY = Reflect.apply;
const HAS_OWN = Object.prototype.hasOwnProperty;
const PT = Promise.prototype.then;
const INPUT_VALUE = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, "value").set;
const AREA_VALUE = Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, "value").set;
const FOCUSABLE = "a[href],area[href],button,input,select,textarea,summary,iframe,[tabindex],[contenteditable]:not([contenteditable=false])";
const TEXT_TYPES = /^(text|search|url|tel|email|password|number)$/;
let synthetic = 0;
let present = 0;
let activeReq = 0;
let abortedGen = 0;
let seenControlGen = 0;
let takenAtGen = 0;
const hookedDocs = new WeakSet();
const expired = (o) => (typeof o.budgetMs === "number" && o.budgetMs <= 0) || performance.now() >= o.until || (typeof o.deadlineEpochMs === "number" && Date.now() >= o.deadlineEpochMs);
const taken = (o) => {
  takenAtGen = Math.max(takenAtGen, o.controlGen || seenControlGen || 1);
};

const held = (f) => {
  synthetic++;
  try {
    return f();
  } finally {
    synthetic--;
  }
};

// (the cursor glides to a point or an element while the agent is present; it never fails the action)
const glide = (o, at, press) => {
  if (!C || !at || performance.now() >= present) return;
  const how = { animate: o.visible === true, press };
  try {
    if (at.nodeType === 1) C.moveToElement(at, how, o.at || null);
    else C.moveTo(at.x, at.y, how, o.at || null);
  } catch (_) {}
};

// (a press and release at x, y on `el`, the pointer's and the mouse's, its focusable ancestor focused, as a click is)
const mouse = (el, x, y) =>
  held(() => {
    const W = el.ownerDocument.defaultView || window;
    const base = { bubbles: true, cancelable: true, composed: true, clientX: x, clientY: y, button: 0, view: W, detail: 1 };
    const pointer = { pointerId: 1, pointerType: "mouse", isPrimary: true };
    el.dispatchEvent(new W.PointerEvent("pointerdown", assign({ buttons: 1 }, pointer, base)));
    const focus = el.dispatchEvent(new W.MouseEvent("mousedown", assign({ buttons: 1 }, base)));
    const f = focus && el.closest ? el.closest(FOCUSABLE) : null;
    if (f && typeof f.focus === "function") f.focus();
    el.dispatchEvent(new W.PointerEvent("pointerup", assign({}, pointer, base)));
    el.dispatchEvent(new W.MouseEvent("mouseup", base));
    el.dispatchEvent(new W.MouseEvent("click", base));
  });

// (the element a key goes to: the focus, followed into same-origin frames)
const deepActive = () => {
  let el = document.activeElement;
  for (;;) {
    let inner = null;
    try {
      inner = el && (el.localName === "iframe" || el.localName === "frame") && el.contentDocument ? el.contentDocument.activeElement : null;
    } catch (_) {}
    if (!inner || inner === el) return el;
    el = inner;
  }
};

const isField = (el) => {
  const W = el.ownerDocument.defaultView || window;
  return el instanceof W.HTMLTextAreaElement || (el instanceof W.HTMLInputElement && TEXT_TYPES.test(el.type));
};

const inputEvent = (el, type, data) => {
  const W = el.ownerDocument.defaultView || window;
  el.dispatchEvent(new W.InputEvent("input", { bubbles: true, composed: true, inputType: type, data }));
};

// (`text` put in a field's selection, or an editable element's; an empty one deletes it)
const insert = (el, text, type) => {
  const doc = el.ownerDocument;
  if (isField(el)) {
    if (el.readOnly || el.disabled) return;
    let s = el.selectionStart, e = el.selectionEnd;
    if (s == null) {
      s = e = el.value.length;
    }
    if (type === "deleteContentBackward" && s === e) s = Math.max(0, s - 1);
    if (type === "deleteContentForward" && s === e) e = Math.min(el.value.length, e + 1);
    const next = el.value.slice(0, s) + text + el.value.slice(e);
    APPLY(el.localName === "textarea" ? AREA_VALUE : INPUT_VALUE, el, [next]);
    try {
      el.setSelectionRange(s + text.length, s + text.length);
    } catch (_) {}
    inputEvent(el, type, text || null);
    return;
  }
  if (!el.isContentEditable) return;
  const command = type === "deleteContentBackward" ? "delete" : type === "deleteContentForward" ? "forwardDelete" : "insertText";
  if (doc.execCommand(command, false, text)) return;
  const sel = doc.getSelection();
  if (!sel || !sel.rangeCount) return;
  const range = sel.getRangeAt(0);
  range.deleteContents();
  if (text) range.insertNode(doc.createTextNode(text));
  range.collapse(false);
  inputEvent(el, type, text || null);
};

// (a field's whole text replaced, as a person's typing over its selection would: `input`, then `change`)
const write = (el, text) => {
  const W = el.ownerDocument.defaultView || window;
  if (el instanceof W.HTMLInputElement || el instanceof W.HTMLTextAreaElement) {
    APPLY(el.localName === "textarea" ? AREA_VALUE : INPUT_VALUE, el, [text]);
    inputEvent(el, text === "" ? "deleteContentBackward" : "insertText", text === "" ? null : text);
    el.dispatchEvent(new W.Event("change", { bubbles: true }));
    return;
  }
  insert(el, text, text === "" ? "deleteContentBackward" : "insertText");
};

// (the next or previous element a Tab reaches)
const tabFrom = (el, back) => {
  const all = Array.from((el.ownerDocument || document).querySelectorAll(FOCUSABLE)).filter((x) => x.tabIndex >= 0 && !x.disabled && x.getClientRects().length);
  if (!all.length) return;
  const at = all.indexOf(el);
  const next = all[(at < 0 ? (back ? all.length - 1 : 0) : at + (back ? all.length - 1 : 1)) % all.length];
  next.focus();
};

// (what the browser does for a key the page let through: Enter submits or activates, Space activates, Tab moves,
// Backspace and Delete erase, a printable key types)
const keyDefault = (el, k, printable) => {
  const W = el.ownerDocument.defaultView || window;
  if (k.key === "Enter") {
    if (el instanceof W.HTMLTextAreaElement || el.isContentEditable) return insert(el, "\n", "insertLineBreak");
    if (el instanceof W.HTMLInputElement && el.form && isField(el)) {
      if (typeof el.form.requestSubmit === "function") el.form.requestSubmit();
      else el.form.submit();
      return;
    }
    if (el.matches && el.matches("a[href],button,summary,[role=button],[role=link],input[type=button],input[type=submit],input[type=reset]")) el.click();
    return;
  }
  // (ControlOrMeta+A: everything in the field selected)
  if ((k.ctrl !== k.meta) && !k.alt && k.key.toLowerCase() === "a") {
    if (isField(el)) return el.select();
    if (!el.isContentEditable) return;
    const range = el.ownerDocument.createRange();
    range.selectNodeContents(el);
    const sel = el.ownerDocument.getSelection();
    sel.removeAllRanges();
    sel.addRange(range);
    return;
  }
  if (k.key === " " && el.matches && el.matches("button,summary,[role=button],input[type=button],input[type=submit],input[type=checkbox],input[type=radio]")) return el.click();
  if (k.key === "Tab") return tabFrom(el, k.shift);
  if (k.key === "Backspace") return insert(el, "", "deleteContentBackward");
  if (k.key === "Delete") return insert(el, "", "deleteContentForward");
  if (printable) insert(el, k.key, "insertText");
};

// (one key: its modifiers pressed in order, keydown, keypress for a printable key or Enter, its default unless
// prevented, then keyup and the modifiers released in reverse, as the Electron app's chord, where the focus is then)
const key = (k0) =>
  held(() => {
    const k = assign({}, k0, { key: k0.shift && [...k0.key].length === 1 ? k0.key.toUpperCase() : k0.key });
    const el = deepActive() || document.body;
    if (!el) return;
    const flags = { altKey: k.alt, ctrlKey: k.ctrl, metaKey: k.meta, shiftKey: k.shift };
    const fire = (at, type, which, mods, extra) => {
      const W = at.ownerDocument.defaultView || window;
      const ev = new W.KeyboardEvent(type, assign({ key: which.key, code: which.code, bubbles: true, cancelable: true, composed: true, view: W }, mods, extra));
      const code = type === "keypress" ? extra.charCode : which.keyCode;
      Object.defineProperties(ev, { keyCode: { value: code }, which: { value: code } });
      return at.dispatchEvent(ev);
    };
    const mods = k.mods || [];
    for (const m of mods) fire(el, "keydown", m, flags, {});
    const printable = [...k.key].length === 1 && !k.alt && !k.ctrl && !k.meta;
    let go = fire(el, "keydown", k, flags, {});
    if (go && (printable || k.key === "Enter")) go = fire(el, "keypress", k, flags, { charCode: printable ? k.key.charCodeAt(0) : 13 });
    if (go) keyDefault(el, k, printable);
    const up = deepActive() || el;
    fire(up, "keyup", k, flags, {});
    for (const m of mods.slice().reverse()) fire(up, "keyup", m, {}, {});
  });

const ops = {
  snapshot: (o) => A.snapshot(o),
  check: (o) => A.check(o.condition),
  // (at a point: what is there; at a target: resolved, scrolled into view and armed by page.js, the press given to
  // what is at its point (the element or within it), then a click from the page if none reached it)
  click: async (o) => {
    if (o.target == null) {
      const el = document.elementFromPoint(o.x, o.y);
      if (!el) return { error: "target_not_found", next: 0 };
      glide(o, { x: o.x, y: o.y }, true);
      mouse(el, o.x, o.y);
      return { x: o.x, y: o.y };
    }
    const r = await A.resolveClick(o.target, o.refs, true);
    if (r.error || typeof r.x !== "number") return r;
    // (let go of, or out of time, while it scrolled: no input)
    if (abortedGen !== o.gen || activeReq !== o.req || expired(o)) return { error: abortedGen !== o.gen ? "user_took_control" : "browser_operation_failed", aborted: true, next: r.next };
    const el = A.element(r.ref);
    if (!el) return assign(r, { error: "stale_element" });
    const hit = document.elementFromPoint(r.x, r.y);
    glide(o, r, true);
    mouse(hit && (hit === el || el.contains(hit)) ? hit : el, r.x, r.y);
    held(() => A.clickIfMissed(el));
    return r;
  },
  fill: (o) => {
    const r = held(() => A.resolveFill(o.target, o.refs, o.text));
    if (r.error) return r;
    const el = A.element(r.ref);
    glide(o, r.point || el, false);
    held(() => write(el, o.text));
    return r;
  },
  press: (o) => {
    let r = { next: 0 };
    if (o.target != null) {
      r = held(() => A.resolveFocus(o.target, o.refs));
      if (r.error) return r;
      glide(o, r.point || A.element(r.ref), false);
    }
    key(o.key);
    return r;
  },
  scroll: (o) => {
    if (o.target == null) return held(() => A.scrollBy(o.x || 0, o.y));
    const r = held(() => A.resolveScrollTo(o.target, o.refs));
    if (!r.error) glide(o, r.point || A.element(r.ref), false);
    return r;
  },
  // (a change handler's dialog holds the page here: the host takes the option as chosen)
  select: (o) => {
    const r = held(() => A.resolveSelect(o.target, o.refs, o.value));
    if (!r.error) glide(o, r.point || A.element(r.ref), true);
    return r;
  },
  // (on with its hold, mode and where the cursor was; off; or the cursor moved to a point or to a ref's element)
  presence: (o) => {
    if (!C) return false;
    if (o.ref != null || typeof o.x === "number") {
      const how = { animate: o.visible === true, press: o.press === true };
      if (o.ref == null) return C.moveTo(o.x, o.y, how, o.at || null);
      const el = A.element(o.ref);
      return el ? C.moveToElement(el, how, o.at || null) : false;
    }
    if (o.on) {
      // (a presence asked before the person took the tab never comes back)
      if (o.controlGen > 0 && o.controlGen <= takenAtGen) return false;
      seenControlGen = Math.max(seenControlGen, o.controlGen || 0);
      hookFrames(document);
      present = performance.now() + o.holdMs;
      return C.activate(o.holdMs, o.at || null, { mode: o.mode });
    }
    present = 0;
    abortedGen++;
    activeReq = 0;
    if (o.taken) taken(o);
    return C.deactivate();
  },
  abort: (o) => {
    if (o.taken) taken(o);
    abortedGen++;
    if (!o.req || o.req === activeReq) activeReq = 0;
    return true;
  },
};

const run = (nonce, req, op, opts) => {
  if (nonce !== N) return;
  const done = (result) => tell({ req, result });
  const failed = (e) => done({ error: "browser_operation_failed", message: String((e && e.message) || e).slice(0, 500) });
  const o = opts || {};
  if (o.expectDoc && o.expectDoc !== D) return done({ error: "document_changed" });
  if (op !== "presence" && op !== "abort") {
    const cg = o.controlGen || 0;
    if (takenAtGen > 0 && cg <= takenAtGen) return done({ error: "user_took_control", aborted: true });
    seenControlGen = Math.max(seenControlGen, cg);
    activeReq = req;
    hookFrames(document);
    assign(o, { req, gen: abortedGen, until: typeof o.budgetMs === "number" ? performance.now() + o.budgetMs : Infinity });
    if (expired(o)) return done({ error: "browser_operation_failed", aborted: true });
  }
  try {
    const r = A && APPLY(HAS_OWN, ops, [op]) ? ops[op](o) : { error: "invalid_input" };
    if (r && typeof r === "object" && r instanceof Promise) APPLY(PT, r, [done, failed]);
    else done(r);
  } catch (e) {
    failed(e);
  }
};

// (a person's own press, key or wheel while the agent is present: the page is theirs from now)
const took = (e) => {
  if (e.isTrusted && synthetic === 0 && performance.now() < present) {
    present = 0;
    taken({});
    abortedGen++;
    activeReq = 0;
    tell({ takeover: true, controlGen: seenControlGen || 1 });
  }
};
const INPUTS = ["pointerdown", "mousedown", "keydown", "wheel"];
// (each same-origin frame's document heard, nested ones too, again as a frame loads a new one or is put in)
const hookDoc = (doc) => {
  if (hookedDocs.has(doc)) return;
  hookedDocs.add(doc);
  for (const type of INPUTS) doc.addEventListener(type, took, { capture: true, passive: true });
  doc.addEventListener("load", onFrameLoad, true);
};
function onFrameLoad(e) {
  const f = e.target;
  if (!f || (f.localName !== "iframe" && f.localName !== "frame")) return;
  try {
    if (f.contentDocument) {
      hookDoc(f.contentDocument);
      hookFrames(f.contentDocument);
    }
  } catch (_) {}
}
function hookFrames(doc) {
  for (const f of doc.querySelectorAll("iframe,frame")) {
    try {
      const inner = f.contentDocument;
      if (inner) {
        hookDoc(inner);
        hookFrames(inner);
      }
    } catch (_) {}
  }
}
hookedDocs.add(document);
document.addEventListener("load", onFrameLoad, true);
for (const type of INPUTS) listen(type, took, { capture: true, passive: true });
