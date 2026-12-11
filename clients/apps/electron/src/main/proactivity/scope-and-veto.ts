// Lane F's front gate (REQ-SENS-04, REQ-F-01, REQ-F-02, REQ-SENS-05): the 0 ms hard vetoes, the scope a card is bound
// to, when the text counts as settled, and what of the text may ever leave this Mac. Everything here is pure and
// synchronous: it runs on every focus message without touching disk or network.
import { createHash } from "node:crypto";

import { FILE_EXTENSIONS_PATTERN, parseFileMention } from "./file-target";
import {
  ANCHOR_CARRYING_VETOES,
  type SensorFocus,
  type SensorVeto,
} from "./sensor-protocol";

/** Apps whose fields are never read for proactivity, whatever their role says. */
export const BUILT_IN_BLOCKED_BUNDLE_IDS: readonly string[] = [
  "com.1password.1password",
  "com.agilebits.onepassword7",
  "com.bitwarden.desktop",
  "org.keepassxc.keepassxc",
  "com.apple.keychainaccess",
  "com.apple.systempreferences",
  "com.apple.Settings",
];

/**
 * PR 1's composers: native chat and mail apps only, where a draft box takes a file. Every other app, every browser
 * included, is dropped at 0 ms and the sensor reads no value there (`ProactivityComposerPolicy` in ComputerUseHost
 * gets this same list). Browsers wait until real-device AX data tells a web message composer from a code or document
 * editor; until then no origin, title or size rule admits one.
 */
/**
 * Browsers. The sensor reads their window's `AXDocument` (the page's address) for the person's site exclusions and
 * lanes T and R's anchors, and no value in them: Main gives it no browser composer origin
 * (`allowedBrowserOriginHosts` stays empty), so every field in a browser is vetoed before it is read.
 */
export const BROWSER_BUNDLE_IDS: readonly string[] = [
  "com.apple.Safari",
  "com.apple.SafariTechnologyPreview",
  "com.google.Chrome",
  "com.google.Chrome.canary",
  "company.thebrowser.Browser",
  "com.microsoft.edgemac",
  "com.brave.Browser",
  "org.mozilla.firefox",
  "com.vivaldi.Vivaldi",
  "com.operasoftware.Opera",
];

export const ALLOWED_COMPOSER_BUNDLE_IDS: ReadonlySet<string> = new Set([
  "com.apple.MobileSMS",
  "com.tinyspeck.slackmacgap",
  "com.hnc.Discord",
  "ru.keepcoder.Telegram",
  "net.whatsapp.WhatsApp",
  "com.electron.lark",
  "com.larksuite.larkApp",
  "com.bytedance.macos.feishu",
  "com.larksuite.macos.lark",
  "com.tencent.xinWeChat",
  "com.apple.mail",
  "com.readdle.SparkDesktop",
  "com.microsoft.Outlook",
  "com.linear",
]);
/**
 * Mail composers: a message body may be tall, so the tall-canvas rule does not apply to them. Their body may be a
 * WebKit `AXWebArea` (Apple Mail's is, measured on a real Mac): the sensor reads one only in these apps
 * (`webAreaComposerBundleIds` of its `configure`), never in a browser.
 */
export const MAIL_BUNDLE_IDS: ReadonlySet<string> = new Set([
  "com.apple.mail",
  "com.readdle.SparkDesktop",
  "com.microsoft.Outlook",
]);
/** A box taller than this outside mail is a document or note canvas, not a message draft. */
export const MAX_COMPOSER_HEIGHT_PT = 320;
/** Search boxes, address bars and password fields. */
const NON_DRAFT_SUBROLES = new Set(["AXSearchField", "AXSecureTextField"]);
/** Only genuine text input roles; AXComboBox (address bars / autocomplete) is excluded. */
const EDITABLE_ROLES = new Set(["AXTextArea", "AXTextField"]);
/** A WebKit editing view: text input only in `MAIL_BUNDLE_IDS`. */
const WEB_AREA_ROLE = "AXWebArea";

/** Minimum geometry for a message/draft composer: excludes tiny rename, tag, and toolbar filter fields. */
const MIN_COMPOSER_WIDTH_PT = 140;
const MIN_COMPOSER_HEIGHT_PT = 22;
/** Top chrome strip where app search bars and browser URL/tab toolbars live. */
const TOP_CHROME_STRIP_PT = 72;

/** Titles browsers give private windows. */
const PRIVATE_WINDOW_MARKERS = [
  "private browsing",
  "incognito",
  "inprivate",
  "private window",
  "无痕",
  "隐私浏览",
  "隱私瀏覽",
  "シークレット",
];

export type VetoReason =
  | SensorVeto
  | "user_blocked_app"
  | "user_blocked_window"
  | "private_window"
  | "not_editable"
  | "non_chat_field"
  | "app_not_allowlisted"
  | "canvas_not_composer"
  | "chrome_or_tiny_field"
  | "session_inactive"
  | "sensor_off";

export interface DeviceEnvironment {
  locked: boolean;
  sessionActive: boolean;
  screenSharing: boolean;
}

/** The person's exclusion `pattern` names this window: its title, or the page's `scheme://host`, contains it. */
export function windowExcluded(pattern: string, title: string) {
  const needle = pattern.trim().toLowerCase();
  return needle !== "" && title.toLowerCase().includes(needle);
}

export interface VetoSettings {
  blockedAppBundleIds: readonly string[];
  blockedWindowPatterns: readonly string[];
}

/**
 * The first reason `focus` must be dropped, or null when it may be considered. A user window pattern matches the
 * window title case-insensitively as plain text, so a pattern cannot be an expensive regular expression.
 */
/** The sensor's privacy markers for private browser windows (ComputerUseHost uses the same list). */
export const PRIVATE_WINDOW_TITLE_MARKERS: readonly string[] = PRIVATE_WINDOW_MARKERS;

export function hardVeto(
  focus: SensorFocus,
  environment: DeviceEnvironment,
  settings: VetoSettings
): VetoReason | null {
  if (environment.locked) return "screen_locked";
  if (!environment.sessionActive) return "session_inactive";
  if (environment.screenSharing) return "screen_sharing";
  if (focus.veto) return focus.veto;
  const app = focus.app;
  const element = focus.element;
  if (!app || !element) return "no_focus";
  if (BUILT_IN_BLOCKED_BUNDLE_IDS.includes(app.bundleId)) return "blocked_app";
  if (settings.blockedAppBundleIds.includes(app.bundleId)) return "user_blocked_app";
  if (element.subrole === "AXSecureTextField" || element.role === "AXSecureTextField")
    return "secure_field";
  if (focus.window?.fullscreen) return "fullscreen";
  const title = (focus.window?.title ?? "").toLowerCase();
  if (PRIVATE_WINDOW_MARKERS.some((marker) => title.includes(marker)))
    return "private_window";
  if (settings.blockedWindowPatterns.some((pattern) => windowExcluded(pattern, title)))
    return "user_blocked_window";
  if ((element.markedTextLength ?? 0) > 0) return "ime_composing";
  if (
    !element.editable ||
    !(
      EDITABLE_ROLES.has(element.role ?? "") ||
      (element.role === WEB_AREA_ROLE && MAIL_BUNDLE_IDS.has(app.bundleId))
    )
  )
    return "not_editable";
  if (NON_DRAFT_SUBROLES.has(element.subrole ?? "")) return "non_chat_field";

  if (!ALLOWED_COMPOSER_BUNDLE_IDS.has(app.bundleId)) return "app_not_allowlisted";

  const frame = element.frame;
  if (
    !frame ||
    frame.width < MIN_COMPOSER_WIDTH_PT ||
    frame.height < MIN_COMPOSER_HEIGHT_PT
  )
    return "chrome_or_tiny_field";
  if (frame.height > MAX_COMPOSER_HEIGHT_PT && !MAIL_BUNDLE_IDS.has(app.bundleId))
    return "canvas_not_composer";
  const windowFrame = focus.window?.frame;
  if (windowFrame && frame.y - windowFrame.y < TOP_CHROME_STRIP_PT)
    return "chrome_or_tiny_field";
  return null;
}

/**
 * Whether a focus may name its anchor to lanes T and R (only its URL's strong anchor, never its text): the privacy
 * vetoes of lane F without its composer checks, since a person reads a thread or an issue rather than types in it.
 * Locked, inactive or shared screens, Comma's own and the person's excluded apps and windows, private windows,
 * full-screen apps and secure fields name nothing.
 */
export function anchorVetoed(
  focus: SensorFocus,
  environment: DeviceEnvironment,
  settings: VetoSettings
): boolean {
  if (environment.locked || !environment.sessionActive || environment.screenSharing)
    return true;
  if (focus.veto !== null && !ANCHOR_CARRYING_VETOES.has(focus.veto)) return true;
  const app = focus.app;
  if (!app) return true;
  if (BUILT_IN_BLOCKED_BUNDLE_IDS.includes(app.bundleId)) return true;
  if (settings.blockedAppBundleIds.includes(app.bundleId)) return true;
  if (focus.window?.fullscreen) return true;
  const title = (focus.window?.title ?? "").toLowerCase();
  if (PRIVATE_WINDOW_MARKERS.some((marker) => title.includes(marker))) return true;
  return settings.blockedWindowPatterns.some((pattern) =>
    windowExcluded(pattern, title)
  );
}

/** REQ-F-02: how long the text must stay unchanged. A CJK input source without `AXMarkedTextRange` waits longer. */
export const STABLE_TEXT_MS = 250;
export const STABLE_TEXT_CJK_MS = 600;
export function stableTextDelayMs(focus: SensorFocus) {
  return focus.cjkInputSource && focus.element?.markedTextLength == null
    ? STABLE_TEXT_CJK_MS
    : STABLE_TEXT_MS;
}

/** The window's peer or title without unread counters and spacing, which change while the conversation does not. */
export function normalizePeerOrTitle(title: string | null | undefined) {
  return (title ?? "")
    .toLowerCase()
    .replace(/[([{]\s*\d+\s*[)\]}]/g, "")
    .replace(/\s+/g, " ")
    .trim();
}

function shortHash(value: string) {
  return createHash("sha256").update(value).digest("hex").slice(0, 24);
}

/**
 * REQ-F-01's `ScopeKey`: `hash(authEpoch, contextEpoch, elementHash, pid, windowID, axRole, axSubrole, peerOrTitle)`.
 * The sensor's element identity replaces the quantized frame: a box that grows a line or a window that moves is the
 * same scope (the card moves with it), and two boxes of one frame and title are not.
 */
export function scopeKey(focus: SensorFocus, authEpoch: number, contextEpoch: number) {
  return shortHash(
    JSON.stringify([
      authEpoch,
      contextEpoch,
      focus.elementHash,
      focus.app?.pid ?? null,
      focus.window?.windowId ?? null,
      focus.element?.role ?? null,
      focus.element?.subrole ?? null,
      normalizePeerOrTitle(focus.window?.title),
    ])
  );
}

/** A hash of the conversation (app and normalized title), for dismissals that outlive one scope. */
export function peerHash(focus: SensorFocus) {
  return shortHash(
    JSON.stringify([
      focus.app?.bundleId ?? null,
      normalizePeerOrTitle(focus.window?.title),
    ])
  );
}

export function inputTextHash(text: string) {
  return shortHash(text);
}

/**
 * The short-lived `contextEpoch`: it moves on every change of app, window, focused field, tab (title) or when the
 * text is cleared, so two same-named conversations or two tabs of one window never share a scope.
 */
export class ContextTracker {
  #epoch = 0;
  #last: { identity: string; text: string } | undefined;

  get epoch() {
    return this.#epoch;
  }

  /**
   * Feeds one focus; returns whether the context changed (any card of the old one must go). The sensor's
   * `focusChangeEpoch` and `elementHash` tell apart two inputs or two tabs of one window with the same title; the
   * frame is not part of it, so a box that grows or a window that moves keeps its context.
   */
  observe(focus: SensorFocus): boolean {
    const identity = JSON.stringify([
      focus.focusChangeEpoch,
      focus.elementHash,
      focus.app?.pid ?? null,
      focus.window?.windowId ?? null,
      focus.element?.role ?? null,
      focus.element?.subrole ?? null,
      normalizePeerOrTitle(focus.window?.title),
    ]);
    const text = focus.element?.value ?? "";
    const last = this.#last;
    this.#last = { identity, text };
    if (!last) {
      this.#epoch++;
      return true;
    }
    if (last.identity !== identity || (last.text.trim() !== "" && text.trim() === "")) {
      this.#epoch++;
      return true;
    }
    return false;
  }

  reset() {
    this.#epoch++;
    this.#last = undefined;
  }
}

/** Normalizes typographic quotes, apostrophes and dashes before checking refusal or cue markers. */
function normalizeText(text: string): string {
  return text
    .replace(/[\u2018\u2019\u201B\u02BC\uFF07]/g, "'")
    .replace(/[\u201C\u201D\uFF02]/g, '"')
    .replace(/[\u2010-\u2015\u2212]/g, "-");
}

/** What reaches lane F's engine for a settled text (`laneFEntry`). */
export type LaneFEntry =
  | { kind: "length" }
  | { kind: "refused" }
  | { kind: "evaluate" };

/**
 * Lane F's front entry: rejects out-of-range lengths and explicit refusals/deferrals/already-sent
 * messages before any recall or outbound request; everything else goes to `LaneFEngine`.
 */
export function laneFEntry(text: string): LaneFEntry {
  const length = [...text.trim()].length;
  if (length < MIN_TEXT_CHARS || length > MAX_TEXT_CHARS) return { kind: "length" };
  if (hasHardRefusal(text)) return { kind: "refused" };
  return { kind: "evaluate" };
}

/** A clause break: what a refusal and the send it refuses never cross. `.` is left out (file names hold it). */
const CLAUSE = String.raw`[^，。！？；,!?;\n]`;
/** What lies between a prohibition and the send it refuses: one clause, and no 了 (`不想再改了先发你` refuses an edit). */
const REFUSED_SPAN = String.raw`[^，。！？；,!?;\n了]`;
/**
 * Outright refusals, deferrals and already-sent statements: refused text never leaves the Mac and
 * never shows a local card.
 */
const HARD_REFUSAL = new RegExp(
  [
    String.raw`(?:严禁|禁止|不\s*要|不用(?!谢)|不必|无需|无须|不需要|没必要|不能|不可以|不准|不许|切勿|先不|暂不|暂时不|不打算|不想|(?<![特分区级类个识差性])别(?![人处的]))${REFUSED_SPAN}{0,12}?(?:发|传|附|给|贴|分享|上传|转发|打开|同步)`,
    String.raw`算了|取消|免了|不发了|不传了|不给了`,
    String.raw`(?:明天|明早|明晚|后天|下周|下次)我?再(?:发|传|给)`,
    String.raw`(?:回头|晚点|晚些|稍后|改天|过两天|待会|等会儿?)(?:再|我再|我)?(?:发|传|给)`,
    String.raw`(?:之后|以后)再(?:发|传|给)`,
    String.raw`等${CLAUSE}{1,12}?(?:以后|之后|再(?:发|传|给))`,
    String.raw`(?:已经|刚才|刚刚|早就)(?:发|传|给)|(?:发|传)过(?:了|去了)`,
    String.raw`\b(?:don'?t|do\s+not|never|no\s+need\s+to|stop|won'?t|will\s+not|shouldn'?t|can'?t|cannot)\s+(?:\w+\s+){0,2}?(?:send|attach|share|upload|forward|open|post|paste|give)\b`,
    String.raw`\bnever\s*mind\b|\bcancel\b|\bforget\s+(?:it|that|about\s+it)\b`,
    String.raw`\bnot\s+(?:sending|attaching|sharing|uploading)\b`,
    String.raw`\balready\s+(?:sent|shared|attached|uploaded|forwarded)\b|\b(?:sent|shared)\s+(?:it\s+)?already\b`,
    String.raw`\b(?:send|share|attach|forward)\b[^.!?;\n]{0,30}?\b(?:later|tomorrow|next\s+(?:week|time))(?=\s*(?:$|[.!?;,，。！？；]))`,
    String.raw`\bnot\s+sure\s+(?:if|whether)\s+(?:i|we)\s+should\b`,
    String.raw`\bno\s+(?:attachment|file|pdf|image|screenshot|doc)s?\b`,
    String.raw`\bno(?:\s*[,，;；!！]|\s+(?:["「\x60]|\S+\.(?:${FILE_EXTENSIONS_PATTERN})(?![A-Za-z0-9_])))`,
  ].join("|"),
  "iu"
);

export function hasHardRefusal(text: string) {
  return HARD_REFUSAL.test(normalizeText(text));
}

/**
 * Low-cost pre-filter for T1: avoids hitting the model on pure chitchat ("哈哈", "好的", "收到"),
 * while letting send offers, deictic pointers ("这个", "那个", "给你看") and file/kind cues through.
 */
const SEND_OR_FILE_CUE =
  /([先再重]?发|传|附|贴|分享|上传|转发|同步|给你看|看下|看看|看一下|甩你|转你|转给|这个|那个|这份|那份|这张|那张|这版|那版|文件|附件|截图|截屏|图片|照片|视频|录屏|录音|音频|文档|表格|幻灯片|压缩包|资料|导出|草稿|报告|方案|合同|报价|发票|清单|纪要|复盘|预算|简历|账单|\b(?:send|sent|attach|share|sharing|upload|here(?:'s|\s+is|\s+are)|take\s+a\s+look|check\s+(?:this|that|it|out)|look\s+at|file|attachment|screenshot|image|photo|picture|video|audio|recording|voice\s*memo|doc|deck|slide|sheet|spreadsheet|archive|export|draft|report|contract|invoice|resume|budget|pdf|ppt|docx?|xlsx?|csv|zip|png|jpe?g|mov|mp4)s?\b|(?<!\blook(?:s|ed|ing)?\s+)\bforward)/i;

export function hasSendOrFileCue(text: string) {
  return (
    SEND_OR_FILE_CUE.test(normalizeText(text)) ||
    parseFileMention(text).hasExplicitMention
  );
}

/** REQ-F-02: the text lengths that may trigger recall. */
export const MIN_TEXT_CHARS = 2;
export const MAX_TEXT_CHARS = 500;
/** REQ-SENS-05: a jump this large between two samples is a paste of someone's text; it stays on this Mac. */
export const BULK_PASTE_CHARS = 200;

export function looksLikeBulkPaste(previous: string, next: string) {
  return next.length - previous.length > BULK_PASTE_CHARS;
}

const REDACTIONS: [RegExp, string][] = [
  [/[\w.+-]+@[\w-]+(\.[\w-]+)+/g, "[email]"],
  [/\b(?:Bearer\s+)[\w\-.~+/]+=*/gi, "[token]"],
  [/\beyJ[\w-]{8,}\.[\w-]{8,}\.[\w-]{8,}\b/g, "[token]"],
  [/\b(?:sk|pk|rk)[-_](?:live|test|proj|ant)?[-_]?[A-Za-z0-9_-]{16,}\b/g, "[secret]"],
  [
    /\b(?:ghp|gho|ghu|ghs|ghr|github_pat|xox[abpr]|AKIA|ASIA)[A-Za-z0-9_-]{12,}\b/g,
    "[secret]",
  ],
  [/\b[A-Fa-f0-9]{32,}\b/g, "[secret]"],
  [/\b[A-Za-z0-9+/_-]{40,}={0,2}/g, "[secret]"],
  [/(?:\+?\d[\d\s-]{8,}\d)/g, "[phone]"],
];

/** REQ-SENS-05: the only form of the text that may leave this Mac: redacted and at most 500 characters. */
export function redactOutboundText(text: string) {
  let out = text;
  for (const [pattern, replacement] of REDACTIONS)
    out = out.replace(pattern, replacement);
  return [...out].slice(0, MAX_TEXT_CHARS).join("");
}
