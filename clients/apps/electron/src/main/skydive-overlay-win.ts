import { BrowserWindow, clipboard, globalShortcut, screen } from "electron";
import type {
  QuickCuaAction,
  QuickCuaCommand,
  QuickCuaConfirm,
  QuickCuaStep,
  QuickCuaStrings,
} from "../quick-chat-host/messages";

// Windows Quick Control Computer overlay for Skydive: a frameless, transparent, always-on-top,
// initially inactive BrowserWindow. SkydiveHost uses the Magnification API
// (MagSetWindowFilterList) to exclude QCC panels and host overlays. GDI fallback
// can include them. System screenshots are unaffected.
// Main pushes state snapshots into the document via executeJavaScript
// and receives button clicks via intercepted `comma-skydive://` navigations, keeping the overlay
// completely sandboxed with zero raw ipcMain channels.

const OVERLAY_WIDTH = 480;
const OVERLAY_HEIGHT = 540;
const BOTTOM_MARGIN = 18;
const MAX_VISIBLE_STEPS = 3;

export function skydivePillLimit(windowWidth: number) {
  return Math.min(440, windowWidth - 2 * 20);
}

export interface SkydiveOverlayWindowLike {
  isDestroyed(): boolean;
  setBounds(bounds: { x: number; y: number; width: number; height: number }): void;
  setAlwaysOnTop(flag: boolean, level?: "screen-saver" | "floating"): void;
  setIgnoreMouseEvents(ignore: boolean, options?: { forward?: boolean }): void;
  showInactive(): void;
  hide(): void;
  destroy(): void;
  loadURL(url: string): Promise<void>;
  on(event: "closed", listener: () => void): void;
  webContents: {
    executeJavaScript(code: string): Promise<unknown>;
    on(
      event: "will-navigate" | "did-finish-load",
      listener: (...args: unknown[]) => void
    ): void;
  };
}

export interface SkydiveShortcutRegistrar {
  register(accelerator: string, callback: () => void): boolean;
  unregister(accelerator: string): void;
}

export interface SkydiveOverlayOptions {
  onAction?(id: QuickCuaAction["id"]): void;
  onCancel(): void;
  onDismiss(): void;
  writeClipboard?(text: string): void;
  onControl?(action: string, value: string): void;
  onConfirmReply(commandId: string, proceed: boolean): void;
  getWorkArea?: () => { x: number; y: number; width: number; height: number };
  createWindow?: (bounds: {
    x: number;
    y: number;
    width: number;
    height: number;
  }) => SkydiveOverlayWindowLike;
  shortcut?: SkydiveShortcutRegistrar;
}

interface OverlayPayload {
  actions: QuickCuaAction[];
  draft?: string;
  draftNonce?: number;
  drafts?: string[];
  draftSession?: number;
  epoch: number;
  controls: { paused: boolean; micOn: boolean; annotationsCount: number };
  labels: QuickCuaStrings["controls"];
  strings: {
    label: string;
    listening: string;
    working: string;
    stop: string;
    confirmTitle: string;
    confirmContinue: string;
    confirmCancel: string;
  };
  running: number;
  level: number;
  steps: QuickCuaStep[];
  speech: string;
  statusLabel: string;
  confirm: QuickCuaConfirm | null;
}

function defaultWorkArea() {
  const point = screen.getCursorScreenPoint();
  return screen.getDisplayNearestPoint(point).workArea;
}

export function skydiveOverlayOptions(bounds: {
  x: number;
  y: number;
  width: number;
  height: number;
}) {
  return {
    ...bounds,
    title: "Quick Control Computer",
    show: false,
    frame: false,
    transparent: true,
    alwaysOnTop: true,
    skipTaskbar: true,
    focusable: true,
    resizable: false,
    movable: false,
    hasShadow: false,
    backgroundColor: "#00000000",
    webPreferences: {
      sandbox: true,
      contextIsolation: true,
      nodeIntegration: false,
    },
  };
}

function defaultCreateWindow(
  bounds: Parameters<typeof skydiveOverlayOptions>[0]
): SkydiveOverlayWindowLike {
  const win = new BrowserWindow(skydiveOverlayOptions(bounds));
  win.setAlwaysOnTop(true, "screen-saver");
  win.setIgnoreMouseEvents(true, { forward: true });
  return win as unknown as SkydiveOverlayWindowLike;
}

export function buildSkydiveOverlayHtml(): string {
  return `<!doctype html>
<html>
<head>
<meta charset="utf-8">
<style>
  :root {
    --surface: rgba(255, 255, 255, 0.94);
    --surface-sub: rgba(244, 245, 247, 0.92);
    --border: rgba(15, 23, 42, 0.10);
    --text: #0f172a;
    --text-muted: #526071;
    --accent: #0f172a;
    --accent-fg: #ffffff;
    --stop-bg: #18181b;
    --stop-fg: #ffffff;
    --track: rgba(15, 23, 42, 0.10);
    --shadow: 0 8px 24px rgba(15, 23, 42, 0.14), 0 1px 3px rgba(15, 23, 42, 0.08);
  }
  @media (prefers-color-scheme: dark) {
    :root {
      --surface: rgba(24, 25, 28, 0.94);
      --surface-sub: rgba(34, 36, 40, 0.92);
      --border: rgba(255, 255, 255, 0.12);
      --text: #f1f5f9;
      --text-muted: #94a3b8;
      --accent: #f8fafc;
      --accent-fg: #0f172a;
      --stop-bg: #f1f5f9;
      --stop-fg: #0f172a;
      --track: rgba(255, 255, 255, 0.14);
      --shadow: 0 10px 28px rgba(0, 0, 0, 0.45), 0 1px 3px rgba(0, 0, 0, 0.30);
    }
  }
  * { box-sizing: border-box; margin: 0; padding: 0; }
  html, body {
    width: 100%;
    height: 100%;
    overflow: hidden;
    background: transparent;
    font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Inter, sans-serif;
    color: var(--text);
    user-select: none;
    -webkit-font-smoothing: antialiased;
  }
  .stack {
    position: fixed;
    left: 0;
    right: 0;
    bottom: 20px;
    max-height: calc(100% - 40px);
    display: flex;
    flex-direction: column;
    align-items: center;
    gap: 8px;
    padding: 0 20px;
  }
  .bubbles {
    display: flex;
    flex-direction: column;
    align-items: center;
    gap: 8px;
    min-height: 72px;
    overflow-y: auto;
    padding: 20px;
    margin: -20px;
    width: calc(100% + 40px);
    scrollbar-width: thin;
  }
  .bubbles:empty, #confirm-slot:empty, .speech-card:empty { display: none; }
  .bubble, .speech-card {
    max-width: 440px;
    padding: 6px 14px 6px 12px;
    border-radius: 16px;
    background: var(--surface);
    border: 0.5px solid var(--border);
    box-shadow: var(--shadow);
    font-size: 13px;
    line-height: 20px;
    color: var(--text);
    white-space: pre-wrap;
    word-break: break-word;
  }
  .bubble {
    flex: none;
    display: flex;
    align-items: flex-start;
    gap: 8px;
    font-weight: 500;
  }
  .bubble-icon {
    flex: 0 0 16px;
    text-align: center;
    font-size: 16px;
    line-height: 20px;
  }
  .bubble.past {
    background: var(--surface-sub);
    color: var(--text-muted);
  }
  .speech-card {
    min-width: 200px;
    max-height: 200px;
    min-height: 46px;
    padding: 12px 16px;
    overflow-y: auto;
    scrollbar-width: thin;
  }
  #confirm-slot, .pill { flex: none; }
  .confirm {
    width: 400px;
    padding: 12px 14px;
    border-radius: 16px;
    background: var(--surface);
    border: 0.5px solid var(--border);
    box-shadow: var(--shadow);
    display: flex;
    flex-direction: column;
    gap: 8px;
  }
  .confirm-head {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 8px;
  }
  .confirm-title-row {
    display: flex;
    align-items: center;
    gap: 6px;
    font-size: 12.5px;
    font-weight: 600;
    color: var(--text);
  }
  .dot {
    width: 7px;
    height: 7px;
    border-radius: 50%;
    background: #d97706;
    flex: none;
  }
  .confirm-timer {
    font-size: 12px;
    font-variant-numeric: tabular-nums;
    color: var(--text-muted);
  }
  .confirm-action {
    max-height: 60px;
    overflow-y: auto;
    font-size: 13px;
    line-height: 1.4;
    color: var(--text);
    word-break: break-word;
  }
  .bar {
    height: 3px;
    border-radius: 999px;
    background: var(--track);
    overflow: hidden;
  }
  .bar-fill {
    height: 100%;
    background: var(--accent);
    border-radius: 999px;
  }
  .confirm-buttons {
    display: flex;
    justify-content: flex-end;
    gap: 8px;
    padding-top: 2px;
  }
  .recovery { flex-wrap: wrap-reverse; margin: 6px 0; }
  .recovery .btn { max-width: 100%; overflow-wrap: anywhere; }
  .recovery .btn:hover { filter: brightness(0.92); }
  .recovery .btn:focus-visible { outline: 2px solid var(--text); outline-offset: 2px; }
  .recovery .btn:active { opacity: 0.75; }
  .btn {
    border: 0.5px solid var(--border);
    border-radius: 999px;
    padding: 5px 12px;
    font-size: 12px;
    font-weight: 500;
    cursor: pointer;
    background: var(--surface-sub);
    color: var(--text);
  }
  .btn.primary {
    background: var(--accent);
    color: var(--accent-fg);
    border-color: transparent;
  }
  .pill {
    height: 42px;
    min-width: 196px;
    max-width: ${skydivePillLimit(OVERLAY_WIDTH)}px;
    padding: 0 8px 0 14px;
    border-radius: 21px;
    background: var(--surface);
    border: 0.5px solid var(--border);
    box-shadow: var(--shadow);
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 10px;
  }
  .pill-label {
    font-size: 13px;
    font-weight: 500;
    color: var(--text);
    white-space: nowrap;
    overflow: hidden;
    text-overflow: ellipsis;
  }
  .stop-wrap {
    position: relative;
    width: 28px;
    height: 28px;
    display: flex;
    align-items: center;
    justify-content: center;
    flex: none;
  }
  .ring {
    position: absolute;
    inset: -3px;
    border-radius: 50%;
    border: 2px solid var(--text-muted);
    opacity: 0.25;
    transform: scale(1);
    pointer-events: none;
  }
  .stop-btn {
    position: relative;
    width: 26px;
    height: 26px;
    border-radius: 50%;
    border: none;
    background: var(--stop-bg);
    color: var(--stop-fg);
    display: flex;
    align-items: center;
    justify-content: center;
    cursor: pointer;
  }
  .stop-sq {
    width: 9px;
    height: 9px;
    border-radius: 2px;
    background: currentColor;
  }

  .pill {gap:6px;animation:enter 240ms cubic-bezier(.22,1,.36,1);transition:width 240ms cubic-bezier(.22,1,.36,1)}
  #controls {display:flex;gap:4px;flex:none}
  #controls button {border:0;height:28px;width:28px;border-radius:50%;display:grid;place-items:center;padding:0;color:var(--text);background:var(--surface-sub);cursor:pointer}
  #controls button:hover {background:var(--track)}
  #controls .resume {width:auto;border-radius:14px;padding:0 12px;background:var(--accent);color:var(--accent-fg)}
  #well:not([hidden]) {display:flex;align-items:center;min-width:196px;height:42px;flex:none;border:.5px solid var(--border);border-radius:21px;background:var(--surface);padding:0 8px 0 14px;box-shadow:var(--shadow);transition:width 240ms cubic-bezier(.22,1,.36,1)}
  #composer {flex:1;min-width:0;border:none;background:transparent;color:var(--text);font:inherit;font-size:13px;outline:none}
  #send {border:0;width:28px;height:28px;border-radius:50%;background:var(--accent);color:var(--accent-fg);cursor:pointer;display:grid;place-items:center}
  #send:disabled {background:var(--surface-sub);color:var(--text-muted);cursor:default}
  .spin {animation:spin 900ms steps(54) infinite}
  .pill-label span {display:inline-block}
  .marquee {animation:scroll 7s steps(320) infinite alternate}
  @keyframes spin {to{transform:rotate(360deg)}}
  @keyframes enter {from{opacity:0;transform:translateY(6px) scale(.96)}}
  @keyframes scroll {0%,15%{transform:translateX(0)}85%,100%{transform:translateX(var(--travel))}}
  @media(prefers-reduced-motion:reduce){.pill,.spin,.marquee,#well:not([hidden]){animation:none;transition:none}}
</style>
</head>
<body>
  <div class="stack">
    <div class="bubbles" id="bubbles"></div>
    <div class="speech-card" id="speech" role="status"></div>
    <div id="confirm-slot"></div>
    <div id="well" hidden><input id="composer" autocomplete="off" />
      <button id="send" disabled><svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-linecap="round" stroke-linejoin="round" stroke-width="2"><path d="M12 20V4M4 12l8-8 8 8"/></svg></button>
    </div>
    <div class="pill">
      <div class="pill-label" id="pill-label"></div>
      <div id="controls"></div>
      <div class="stop-wrap">
        <div class="ring" id="ring"></div>
        <button class="stop-btn" id="stop-btn" type="button"><span class="stop-sq"></span></button>
      </div>
    </div>
  </div>
<script>
  function send(params) {
    window.location.href = "comma-skydive://action?" + new URLSearchParams(params).toString();
  }
  let interactiveOn = false;
  function setInteractive(on) {
    if (interactiveOn === on) return;
    interactiveOn = on;
    send({ type: "interactive", on: on ? "1" : "0" });
  }
  function bindInteractive(el) {
    if (!el) return;
    el.addEventListener("pointerenter", () => setInteractive(true));
    el.addEventListener("pointerleave", () => setInteractive(false));
  }
  bindInteractive(document.querySelector(".pill"));
  const speech = document.getElementById("speech");
  bindInteractive(speech);
  document.addEventListener("pointerleave", () => setInteractive(false));
  window.addEventListener("blur", () => setInteractive(false));
  document.getElementById("stop-btn").addEventListener("click", () => send({ type: "stop" }));
  const composer = document.getElementById("composer");
  const controls = document.getElementById("controls");
  const well = document.getElementById("well");
  const submit = document.getElementById("send");
  bindInteractive(well);
  let pending=[], composing=false;
  function restore() {
    if (composing || composer.value || !pending.length) return;
    composer.value=pending.shift();
    well.hidden=false;
    composer.oninput();
    composer.focus();
  }
  composer.addEventListener("compositionstart",()=>{composing=true});
  composer.addEventListener("compositionend",()=>{composing=false;restore()});
  composer.oninput = (event) => {
    if (!event?.isComposing) restore();
    submit.disabled = !composer.value.trim() || new TextEncoder().encode(composer.value).length > 8192;
  };
  submit.onclick = () => {
    if (composing || submit.disabled || well.hidden) return;
    control("send_text", composer.value);
    composer.value = "";
    submit.disabled = well.hidden = true;
    restore();
  };
  let draftNonce=0;
  let current, signature, previousSteps, lastConfirmId;
  function control(action,value="") { send({type:"control",epoch:String(current.epoch),action,value}); }
  window.addEventListener("keydown", (e) => {
    if (e.isComposing || !document.hasFocus() || !current) return;
    if (!well.hidden) {
      if (e.key === "Enter" || e.key === "Escape") {
        e.preventDefault();
        if (e.key === "Enter") submit.click();
        else well.hidden = true;
      }
      return;
    }
    if (current.actions?.length && e.key === "Escape") {
      e.preventDefault();
      if (!e.repeat) send({type:"dismiss"});
      return;
    }
    if(current.confirm?.id && !e.shiftKey && !e.ctrlKey && !e.altKey && !e.metaKey && ["Enter","Tab","Escape"].includes(e.key)){
      e.preventDefault();
      if(!e.repeat) send({type:"confirm",id:current.confirm.id,continue:e.key==="Escape"?"0":"1"});
    }
  });
  function resetComposer() {
    pending=[];
    composing=false;
    draftNonce=0;
    well.hidden=submit.disabled=true;
    composer.value="";
    signature="";
    current=previousSteps=lastConfirmId=undefined;
  }
  function drawControls(state) {
    if(current?.epoch!==state.epoch || (current?.draftSession!=null && current.draftSession!==state.draftSession)) resetComposer();
    current=state;
    if(state.draft && state.draftNonce>draftNonce){
      const batch=state.drafts ?? [state.draft];
      pending=pending.concat(batch.slice(draftNonce-state.draftNonce).filter(Boolean)).slice(-32);
      draftNonce=state.draftNonce;
      restore();
    }
    const labels=state.labels || {resume:"Resume",paused:"Paused",mute:"Mute",unmute:"Unmute",type:"Type a follow-up",copied:"Copied"};
    const c=state.controls;
    const label=document.getElementById("pill-label");
    const title=c.paused?labels.paused:state.statusLabel || (state.running ? state.strings.working : state.strings.listening);
    const key=JSON.stringify([title,c.paused,c.micOn,labels]);
    if(key===signature) return;
    signature=key;
    controls.replaceChildren();
    composer.placeholder=labels.type;
    submit.setAttribute("aria-label", labels.send || "Send");
    function button(name,path,click){
      const b=document.createElement("button");
      b.title=name;b.setAttribute("aria-label",name);b.onclick=click;
      if(path) b.innerHTML='<svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="'+path+'"/></svg>';
      else { b.textContent=name;b.className="resume"; }
      controls.append(b);
    }
    button(c.micOn?labels.mute:labels.unmute,"M9 5a3 3 0 0 1 6 0v6a3 3 0 0 1-6 0zM5 10v1a7 7 0 0 0 14 0v-1M12 18v4"+(c.micOn?"":"M3 3l18 18"),()=>control("set_mic",c.micOn?"0":"1"));
    button(labels.type,"M2 5h20v14H2zM6 9h.5M10 9h.5M14 9h.5M18 9h.5M7 15h10",()=>{well.hidden=!well.hidden;if(!well.hidden)composer.focus()});
    if(c.paused) button(labels.resume,null,()=>control("resume"));
    const span=document.createElement("span");span.textContent=title;label.replaceChildren(span);
    const pill=label.parentElement;
    well.style.width=pill.style.width=Math.min(${skydivePillLimit(OVERLAY_WIDTH)},span.scrollWidth+controls.offsetWidth+68)+"px";
    const fit=()=>{const diff=label.clientWidth-span.scrollWidth;span.style.setProperty("--travel",diff+"px");span.classList.toggle("marquee",diff<0)};
    pill.ontransitionend=fit;fit();
  }
  window.__skydiveUpdate = function(state) {
    if (!state) {
      current = undefined;
      interactiveOn = false;
      previousSteps = "";
      resetComposer();
      document.getElementById("bubbles").replaceChildren();
      document.getElementById("confirm-slot").replaceChildren();
      controls.replaceChildren();
      speech.textContent="";
      return;
    }
    drawControls(state);
    const reply = state.speech || "";
    if (speech.textContent !== reply) {
      const continued = reply.startsWith(speech.textContent);
      speech.textContent = reply;
      if (!continued) speech.scrollTop = 0;
    }
    const stopBtn = document.getElementById("stop-btn");
    stopBtn.title = state.strings.stop;
    const ring = document.getElementById("ring");
    const lvl = Math.max(0, Math.min(1, Number(state.level) || 0));
    ring.style.transform = "scale(" + (1 + lvl * 0.35).toFixed(3) + ")";
    ring.style.opacity = (0.18 + lvl * 0.65).toFixed(3);

    const bubbles = document.getElementById("bubbles");
    const position = bubbles.scrollTop;
    const stepsKey=JSON.stringify([state.epoch,state.steps,state.actions]); if(stepsKey!==previousSteps){ previousSteps=stepsKey;
    bubbles.innerHTML = "";
    const steps = Array.isArray(state.steps) ? state.steps.slice(-${MAX_VISIBLE_STEPS}) : [];
    for (const [idx, step] of steps.entries()) {
      const el = document.createElement("div");
      el.className = "bubble" + (step.state === "past" ? " past" : "");
      const icon = document.createElement("span");
      icon.className = "bubble-icon";
      icon.setAttribute("aria-hidden", "true");
      icon.textContent = { past: "✓", done: "✓", stopped: "■", failed: "⚠︎", working: "" }[step.state];
      const text = document.createElement("span");
      text.textContent = step.text || "";
      if(step.state==="working") icon.innerHTML='<svg class="spin" width="14" height="14" viewBox="0 0 16 16"><path d="M8 2a6 6 0 1 1-6 6" stroke="currentColor" fill="none" stroke-width="2" stroke-linecap="round"/></svg>';
      if(idx === steps.length-1 && state.actions?.length) {
        const buttons = document.createElement("div");
        buttons.className = "confirm-buttons recovery";
        for (const action of state.actions.slice().reverse()) {
          const button = document.createElement("button");
          button.type = "button";
          button.className = action.primary ? "btn primary" : "btn";
          button.textContent = action.label;
          button.onclick = () => send({type:"cuaAction",epoch:String(state.epoch),action:action.id});
          buttons.append(button);
        }
        text.append(buttons);
      } else if(step.state==="failed"){
        el.style.cursor="copy";
        let timer;
        el.onclick = () => {
          send({type:"copy", index:String(idx), epoch:String(state.epoch)});
          text.textContent = state.labels?.copied || "Copied";
          clearTimeout(timer);
          timer = setTimeout(() => text.textContent = step.text, 1200);
        };
      }
      el.append(icon, text);
      bindInteractive(el);
      bubbles.appendChild(el);
    }

    bubbles.scrollTop = position;
    }
    const slot = document.getElementById("confirm-slot");
    const scroll = lastConfirmId && lastConfirmId === state.confirm?.id
      ? slot.querySelector(".confirm-action")?.scrollTop || 0 : 0;
    lastConfirmId = state.confirm?.id;
    slot.innerHTML = "";
    if (state.confirm && state.confirm.id) {
      const c = state.confirm;
      const secs = Math.max(0, Math.ceil((c.remainingMs || 0) / 1000));
      const pct = c.totalMs > 0 ? Math.max(0, Math.min(100, (c.remainingMs / c.totalMs) * 100)) : 0;
      const card = document.createElement("div");
      card.className = "confirm";
      const head = document.createElement("div");
      head.className = "confirm-head";
      const titleRow = document.createElement("div");
      titleRow.className = "confirm-title-row";
      const dot = document.createElement("span");
      dot.className = "dot";
      const title = document.createElement("span");
      title.textContent = state.strings.confirmTitle;
      titleRow.append(dot, title);
      const timer = document.createElement("span");
      timer.className = "confirm-timer";
      timer.textContent = secs + "s";
      head.append(titleRow, timer);

      const action = document.createElement("div");
      action.className = "confirm-action";
      action.textContent = c.action || "";

      const bar = document.createElement("div");
      bar.className = "bar";
      const fill = document.createElement("div");
      fill.className = "bar-fill";
      fill.style.width = pct.toFixed(1) + "%";
      bar.appendChild(fill);

      const btns = document.createElement("div");
      btns.className = "confirm-buttons";
      const cancelBtn = document.createElement("button");
      cancelBtn.className = "btn";
      cancelBtn.type = "button";
      cancelBtn.textContent = state.strings.confirmCancel;
      cancelBtn.addEventListener("click", () =>
        send({ type: "confirm", id: c.id, continue: "0" })
      );
      const contBtn = document.createElement("button");
      contBtn.className = "btn primary";
      contBtn.type = "button";
      contBtn.textContent = state.strings.confirmContinue;
      contBtn.addEventListener("click", () =>
        send({ type: "confirm", id: c.id, continue: "1" })
      );
      btns.append(cancelBtn, contBtn);
      card.append(head, action, bar, btns);
      bindInteractive(card);
      slot.appendChild(card);
      action.scrollTop=scroll;
    }
  };
</script>
</body>
</html>`;
}

export class SkydiveOverlayWindow {
  #win: SkydiveOverlayWindowLike | undefined;
  #loaded = false;
  #visible = false;
  #epoch: number | undefined;
  #payload: OverlayPayload | undefined;
  #emergencyAccelerator: string | undefined;

  constructor(private readonly opts: SkydiveOverlayOptions) {}

  get visible() {
    return this.#visible;
  }

  get epoch() {
    return this.#epoch;
  }

  show(epoch: number, strings: QuickCuaStrings) {
    this.#epoch = epoch;
    this.#payload = {
      epoch,
      labels: strings.controls,
      controls: { paused: false, micOn: false, annotationsCount: 0 },
      strings: {
        label: strings.label,
        listening: strings.listening,
        working: strings.working,
        stop: strings.stop,
        confirmTitle: strings.confirmTitle ?? "Confirm action",
        confirmContinue: strings.confirmContinue ?? "Continue",
        confirmCancel: strings.confirmCancel ?? "Cancel",
      },
      running: 0,
      level: 0,
      actions: [],
      steps: [],
      speech: "",
      statusLabel: "",
      confirm: null,
    };
    const win = this.#ensure();
    win.setIgnoreMouseEvents(true, { forward: true });
    win.setBounds(this.#bounds());
    win.showInactive();
    this.#visible = true;
    this.#registerEmergencyStop();
    this.#flush();
  }

  apply(command: QuickCuaCommand) {
    if (command.type === "cuaClose") {
      this.hide();
      return;
    }
    if (command.type !== "cuaStatus") return;
    if (this.#epoch === undefined || command.epoch !== this.#epoch || !this.#payload)
      return;
    if (command.draftSession !== this.#payload.draftSession) {
      delete this.#payload.draft;
      delete this.#payload.drafts;
      delete this.#payload.draftNonce;
    }
    this.#payload = {
      ...this.#payload,
      ...(command.draftSession !== undefined
        ? { draftSession: command.draftSession }
        : {}),
      ...(command.draft && command.draftNonce
        ? {
            draft: command.draft,
            drafts: command.drafts ?? [command.draft],
            draftNonce: command.draftNonce,
          }
        : {}),
      controls: command.controls ?? this.#payload.controls,
      running: command.running,
      level: command.level ?? 0,
      speech: command.speech ?? "",
      statusLabel: command.statusLabel ?? "",
      actions: command.actions ?? [],
      steps: command.steps.slice(-MAX_VISIBLE_STEPS),
      confirm: command.confirm ?? null,
    };
    this.#flush();
  }

  hide() {
    this.#unregisterEmergencyStop();
    this.#visible = false;
    this.#payload = undefined;
    this.#epoch = undefined;
    if (this.#win && !this.#win.isDestroyed()) {
      this.#win.setIgnoreMouseEvents(true, { forward: true });
      this.#win.hide();
      if (this.#loaded)
        void this.#win.webContents
          .executeJavaScript("window.__skydiveUpdate?.(null)")
          .catch(() => undefined);
    }
  }

  close() {
    this.#unregisterEmergencyStop();
    this.#visible = false;
    this.#payload = undefined;
    this.#epoch = undefined;
    const win = this.#win;
    this.#win = undefined;
    this.#loaded = false;
    if (win && !win.isDestroyed()) win.destroy();
  }

  #bounds() {
    const area = (this.opts.getWorkArea ?? defaultWorkArea)();
    return {
      x: Math.round(area.x + (area.width - OVERLAY_WIDTH) / 2),
      y: Math.round(area.y + area.height - OVERLAY_HEIGHT - BOTTOM_MARGIN),
      width: OVERLAY_WIDTH,
      height: OVERLAY_HEIGHT,
    };
  }

  #ensure(): SkydiveOverlayWindowLike {
    if (this.#win && !this.#win.isDestroyed()) return this.#win;
    const win = (this.opts.createWindow ?? defaultCreateWindow)(this.#bounds());
    this.#win = win;
    this.#loaded = false;
    win.setIgnoreMouseEvents(true, { forward: true });
    win.on("closed", () => {
      if (this.#win === win) {
        this.#unregisterEmergencyStop();
        this.#win = undefined;
        this.#loaded = false;
        this.#visible = false;
      }
    });
    win.webContents.on("did-finish-load", () => {
      if (this.#win !== win) return;
      this.#loaded = true;
      this.#flush();
    });
    win.webContents.on("will-navigate", (rawEvent, rawUrl) => {
      const event = rawEvent as { preventDefault(): void };
      const urlText = typeof rawUrl === "string" ? rawUrl : "";
      if (!urlText.startsWith("comma-skydive://")) return;
      event.preventDefault();
      this.#handleActionUrl(urlText);
    });
    const html = buildSkydiveOverlayHtml();
    void win
      .loadURL(`data:text/html;charset=utf-8,${encodeURIComponent(html)}`)
      .catch(() => undefined);
    return win;
  }

  #handleActionUrl(urlText: string) {
    let parsed: URL;
    try {
      parsed = new URL(urlText);
    } catch {
      return;
    }
    const type = parsed.searchParams.get("type");
    if (type === "interactive" && this.#visible) {
      const on = parsed.searchParams.get("on") === "1";
      if (this.#win && !this.#win.isDestroyed()) {
        this.#win.setIgnoreMouseEvents(!on, on ? undefined : { forward: true });
      }
      return;
    }
    if (type === "stop") {
      this.opts.onCancel();
      this.hide();
      return;
    }
    if (type === "dismiss") {
      this.opts.onDismiss();
      this.hide();
      return;
    }
    if (
      type === "control" &&
      this.#visible &&
      parsed.searchParams.get("epoch") === String(this.#epoch)
    ) {
      this.opts.onControl?.(
        parsed.searchParams.get("action") ?? "",
        parsed.searchParams.get("value") ?? ""
      );
      return;
    }
    if (type === "cuaAction") {
      const action = this.#payload?.actions?.find(
        (item) => item.id === parsed.searchParams.get("action")
      );
      if (
        action &&
        this.#visible &&
        parsed.searchParams.get("epoch") === String(this.#epoch)
      )
        this.opts.onAction?.(action.id);
      return;
    }
    if (type === "copy") {
      const index = parsed.searchParams.get("index");
      if (
        !this.#visible ||
        parsed.searchParams.get("epoch") !== String(this.#epoch) ||
        !index ||
        !/^[0-9]+$/.test(index)
      )
        return;
      const step = this.#payload?.steps[Number(index)];
      if (step?.state === "failed" && step.text) {
        if (this.opts.writeClipboard)
          this.opts.writeClipboard(step.copyText ?? step.text);
        else clipboard.writeText(step.copyText ?? step.text);
      }
      return;
    }
    if (type === "confirm") {
      const id = parsed.searchParams.get("id") ?? "";
      const proceed = parsed.searchParams.get("continue") === "1";
      if (id) this.opts.onConfirmReply(id, proceed);
    }
  }

  #registerEmergencyStop() {
    if (this.#emergencyAccelerator) return;
    const shortcut = this.opts.shortcut ?? globalShortcut;
    const trigger = () => {
      this.opts.onCancel();
      this.hide();
    };
    const accelerator = "CommandOrControl+Alt+End";
    try {
      if (shortcut.register(accelerator, trigger)) {
        this.#emergencyAccelerator = accelerator;
      }
    } catch {
      // Ignore registration errors when another app already owns the accelerator.
    }
  }

  #unregisterEmergencyStop() {
    const accelerator = this.#emergencyAccelerator;
    if (!accelerator) return;
    this.#emergencyAccelerator = undefined;
    const shortcut = this.opts.shortcut ?? globalShortcut;
    try {
      shortcut.unregister(accelerator);
    } catch {
      // Ignore teardown errors when app is quitting.
    }
  }

  #flush() {
    if (!this.#loaded || !this.#win || this.#win.isDestroyed() || !this.#payload)
      return;
    // The clipboard handler in Main owns the original text.
    const payload = {
      ...this.#payload,
      steps: this.#payload.steps.map(({ state, text }) => ({ state, text })),
    };
    const code = `window.__skydiveUpdate && window.__skydiveUpdate(${JSON.stringify(payload)})`;
    delete this.#payload.drafts;
    delete this.#payload.draft;
    delete this.#payload.draftNonce;
    void this.#win.webContents.executeJavaScript(code).catch(() => undefined);
  }
}
