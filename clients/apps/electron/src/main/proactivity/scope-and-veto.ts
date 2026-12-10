// Lane F's front gate (REQ-SENS-04, REQ-F-01, REQ-F-02, REQ-SENS-05): the 0 ms hard vetoes, the scope a card is bound
// to, when the text counts as settled, and what of the text may ever leave this Mac. Everything here is pure and
// synchronous: it runs on every focus message without touching disk or network.
import { createHash } from "node:crypto";

import { FILE_EXTENSIONS_PATTERN, parseFileMention } from "./file-target";
import type { SensorFocus, SensorVeto } from "./sensor-protocol";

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
/** Mail composers: a message body may be tall, so the tall-canvas rule does not apply to them. */
const MAIL_BUNDLE_IDS: ReadonlySet<string> = new Set([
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
  if (!element.editable || !EDITABLE_ROLES.has(element.role ?? ""))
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

/** Normalizes typographic quotes, apostrophes and dashes before checking negation markers. */
function normalizeNegationText(text: string): string {
  return text
    .replace(/[\u2018\u2019\u201B\u02BC\uFF07]/g, "'")
    .replace(/[\u201C\u201D\uFF02]/g, '"')
    .replace(/[\u2010-\u2015\u2212]/g, "-");
}

/**
 * REQ-F-01: explicit negation, refusal or exclusion markers. Because regex cannot prove negation scope across
 * arbitrary clauses (e.g. `Please don’t attach red.pdf`, `不要把 red.pdf 发给我`, `Please do not open red.pdf`,
 * `Please attach “blue.pdf”, not “red.pdf”`), any file-intent text carrying a clear negation or exclusion
 * marker fails closed and abstains/withdraws immediately. Used by both initial eligibility and keeping a shown
 * card on screen.
 */
const NEGATIVE_INTENT = new RegExp(
  [
    // English negation, refusal and contrast/exclusion markers (post apostrophe/quote normalization;
    // apostrophe is optional in contractions so informal spellings like `dont`/`cant` also veto).
    String.raw`\b(?:not|never|none|nothing|neither|nor|cannot|can'?t|won'?t|wouldn'?t|shouldn'?t|couldn'?t|mustn'?t|don'?t|doesn'?t|didn'?t|isn'?t|aren'?t|wasn'?t|weren'?t|haven'?t|hasn'?t|hadn'?t)\b`,
    String.raw`\b(?:never\s*mind|cancel|skip|avoid|stop|without|except|instead\s+of|rather\s+than|other\s+than|forget\s+(?:it|that|about))\b`,
    String.raw`\bno\s+(?:need|longer|attachment|file|pdf|image|screenshot|doc|more)\b`,
    String.raw`\bno(?:\s*[,，;；!！]|\s+(?:["「\x60]|\S+\.(?:${FILE_EXTENSIONS_PATTERN})(?![A-Za-z0-9_])))`,
    // Chinese negation, modal prohibition, refusal and contrast/exclusion markers
    // (guarding non-negation words like 特别/别人/不用谢).
    String.raw`(?:不\s*要|不能|不可(?:以)?|不得|不行|不许|不准|不该|不应该|不应|不用(?!谢)|不必|无需|无须|不需|不需要|没必要|不打算|不想|不再|不准备|不建议|先不|暂不|不\s*把|不\s*给|不发|不传|不附|不贴|不放|不看|不打开|不分享|不上传|不转发|不是|而不是|并非|而非|禁止|严禁|切勿|切忌|算了|取消|免了|免得|除了|排除|勿|莫)`,
    String.raw`(?<![特分区级类个识差性])别(?![人处])`,
  ].join("|"),
  "iu"
);
export function hasNegativeIntent(text: string) {
  return NEGATIVE_INTENT.test(normalizeNegationText(text));
}

/** REQ-F-04 T0-A: an action verb. */
const ACTION_VERB =
  /(发(?=给|一下|个|下|过去|你|我|送|张|份|这|那|截|图|文|附|[a-z])|附上|传给|传一下|传过去|传个|贴一下|贴上|给你看|\bsend\b|\battach|\bshare\b|\bupload|\bforward\b)/i;
/** REQ-F-04 T0-A: an explicit file object. */
const FILE_NOUN =
  /(截图|截屏|文件|附件|导出|pdf|图片|照片|图|表格|文档|screenshot|screen\s*shot|file|attachment|export|image|photo|picture|doc\b|deck|slides|spreadsheet)/i;
export function hasActionVerb(text: string) {
  return ACTION_VERB.test(text);
}
export function hasFileNoun(text: string) {
  return FILE_NOUN.test(text);
}
/** An explicit file name, an extension or a quoted proper name: what lets the cold Spotlight lookup run. */
export function hasExplicitFileReference(text: string) {
  return parseFileMention(text).hasExplicitMention;
}
/**
 * REQ-F-02: the text may lead to a file suggestion: 2 to 500 characters, it names a file or a kind of file, and
 * nothing in it takes the wish back. The first decision and keeping a card on screen use this same test.
 */
export function isTextEligibleForFileSuggestion(text: string) {
  const length = [...text.trim()].length;
  return (
    length >= MIN_TEXT_CHARS &&
    length <= MAX_TEXT_CHARS &&
    hasFileIntent(text) &&
    !hasNegativeIntent(text)
  );
}

/** REQ-F-02's intent filter: something in the text names a file or a kind of file. */
export function hasFileIntent(text: string) {
  return hasFileNoun(text) || hasExplicitFileReference(text);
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
