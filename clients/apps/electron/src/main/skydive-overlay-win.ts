import { BrowserWindow, globalShortcut, screen } from "electron";
import type {
  QuickCuaCommand,
  QuickCuaConfirm,
  QuickCuaStep,
  QuickCuaStrings,
} from "../quick-chat-host/messages";

// Windows Quick Control Computer overlay for Skydive: a frameless, transparent, always-on-top,
// non-focusable BrowserWindow. SkydiveHost excludes layered windows from its own capture.
// Main pushes state snapshots into the document via executeJavaScript
// and receives button clicks via intercepted `comma-skydive://` navigations, keeping the overlay
// completely sandboxed with zero raw ipcMain channels.

const OVERLAY_WIDTH = 480;
const OVERLAY_HEIGHT = 440;
const BOTTOM_MARGIN = 18;
const MAX_VISIBLE_STEPS = 3;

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
  onCancel(): void;
  onDismiss(): void;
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

function defaultCreateWindow(bounds: {
  x: number;
  y: number;
  width: number;
  height: number;
}): SkydiveOverlayWindowLike {
  const win = new BrowserWindow({
    ...bounds,
    show: false,
    frame: false,
    transparent: true,
    alwaysOnTop: true,
    skipTaskbar: true,
    focusable: false,
    resizable: false,
    movable: false,
    hasShadow: false,
    backgroundColor: "#00000000",
    webPreferences: {
      sandbox: true,
      contextIsolation: true,
      nodeIntegration: false,
    },
  });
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
    max-width: 340px;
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
</style>
</head>
<body>
  <div class="stack">
    <div class="bubbles" id="bubbles"></div>
    <div class="speech-card" id="speech" role="status"></div>
    <div id="confirm-slot"></div>
    <div class="pill">
      <div class="pill-label" id="pill-label"></div>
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
  window.addEventListener("keydown", (e) => {
    if (e.key === "Escape") send({ type: "dismiss" });
  });
  window.__skydiveUpdate = function(state) {
    const label = document.getElementById("pill-label");
    label.textContent = state.statusLabel || (state.running > 0 ? state.strings.working : state.strings.listening);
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
    bubbles.innerHTML = "";
    const steps = Array.isArray(state.steps) ? state.steps.slice(-${MAX_VISIBLE_STEPS}) : [];
    for (const step of steps) {
      const el = document.createElement("div");
      el.className = "bubble" + (step.state === "past" ? " past" : "");
      const icon = document.createElement("span");
      icon.className = "bubble-icon";
      icon.setAttribute("aria-hidden", "true");
      icon.textContent = { past: "✓", done: "✓", stopped: "■", failed: "⚠︎", working: "◌" }[step.state];
      const text = document.createElement("span");
      text.textContent = step.text || "";
      el.append(icon, text);
      bindInteractive(el);
      bubbles.appendChild(el);
    }

    bubbles.scrollTop = position;
    const slot = document.getElementById("confirm-slot");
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
    this.#payload = {
      ...this.#payload,
      running: command.running,
      level: command.level ?? 0,
      speech: command.speech ?? "",
      statusLabel: command.statusLabel ?? "",
      steps: command.steps.slice(-MAX_VISIBLE_STEPS),
      confirm: command.confirm ?? null,
    };
    this.#flush();
  }

  hide() {
    this.#unregisterEmergencyStop();
    this.#visible = false;
    this.#epoch = undefined;
    if (this.#win && !this.#win.isDestroyed()) {
      this.#win.setIgnoreMouseEvents(true, { forward: true });
      this.#win.hide();
    }
  }

  close() {
    this.#unregisterEmergencyStop();
    this.#visible = false;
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
    if (type === "interactive") {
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
    const code = `window.__skydiveUpdate && window.__skydiveUpdate(${JSON.stringify(this.#payload)})`;
    void this.#win.webContents.executeJavaScript(code).catch(() => undefined);
  }
}
