// Reject private or unsupported contexts before retaining content. Only redacted text may reach the ranker.
import { createHash } from "node:crypto";

import { FILE_EXTENSIONS_PATTERN, parseFileMention } from "./file-target";
import {
  ANCHOR_CARRYING_VETOES,
  type SensorFocus,
  type SensorVeto,
} from "./sensor-protocol";

export const BUILT_IN_BLOCKED_BUNDLE_IDS: readonly string[] = [
  "com.1password.1password",
  "com.agilebits.onepassword7",
  "com.bitwarden.desktop",
  "org.keepassxc.keepassxc",
  "com.apple.keychainaccess",
  "com.apple.Passwords",
  "com.apple.systempreferences",
  "com.apple.Settings",
];
export const OWN_BUNDLE_ID_PREFIX = "surf.comma.";

export function isBuiltInBlockedBundleId(bundleId: string): boolean {
  return (
    BUILT_IN_BLOCKED_BUNDLE_IDS.includes(bundleId) ||
    bundleId.startsWith(OWN_BUNDLE_ID_PREFIX)
  );
}

// Browsers allow multiline AXTextArea composers, and AXWebArea on allowlisted document hosts.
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

export const ALLOWED_BROWSER_DOC_HOSTS: readonly string[] = [
  "notion.so",
  "docs.google.com",
  "drive.google.com",
  "feishu.cn",
  "larksuite.com",
];

export const SUITE_DOC_PATH_PREFIXES: readonly string[] = [
  "/docx/",
  "/docs/",
  "/wiki/",
  "/sheets/",
  "/base/",
  "/minutes/",
  "/mindnotes/",
];

const PARENT_MUTABLE_HOSTS = new Set(["feishu.cn", "larksuite.com", "notion.so"]);

export function isSiteHostname(host: string): boolean {
  if (host.length < 1 || host.length > 160 || !host.includes(".")) return false;
  for (const label of host.split(".")) {
    if (
      label.length === 0 ||
      label.length > 63 ||
      label.startsWith("-") ||
      label.endsWith("-")
    )
      return false;
    for (let i = 0; i < label.length; i++) {
      const c = label.charCodeAt(i);
      const isLower = c >= 0x61 && c <= 0x7a;
      const isDigit = c >= 0x30 && c <= 0x39;
      if (!isLower && !isDigit && c !== 0x2d) return false;
    }
  }
  return true;
}

export function normalizeSiteHost(host: string | null | undefined): string | null {
  if (!host) return null;
  const lower = host.trim().toLowerCase();
  const clean = lower.startsWith("www.") ? lower.slice(4) : lower;
  return isSiteHostname(clean) ? clean : null;
}

export function httpsOriginHost(origin: string | null | undefined): string | null {
  if (!origin) return null;
  if (
    Buffer.byteLength(origin, "utf8") > 512 ||
    origin.includes("\r") ||
    origin.includes("\n") ||
    origin.includes("\0")
  )
    return null;
  const raw = origin.trim().toLowerCase();
  if (!raw.startsWith("https://") || /[@?#\\]/.test(raw)) return null;
  const authority = raw.slice(8);
  const slash = authority.indexOf("/");
  if (slash >= 0 && slash !== authority.length - 1) return null;
  let url: URL;
  try {
    url = new URL(raw);
  } catch {
    return null;
  }
  if (url.protocol !== "https:" || url.username !== "" || url.password !== "")
    return null;
  const host = url.hostname.toLowerCase();
  return isSiteHostname(host) ? host : null;
}

export function pageOriginHost(origin: string | null | undefined): string | null {
  const host = httpsOriginHost(origin);
  return host ? normalizeSiteHost(host) : null;
}

export function anchorUrlSiteHost(url: string | null | undefined): string | null {
  if (!url) return null;
  if (
    Buffer.byteLength(url, "utf8") > 2_048 ||
    url.includes("\r") ||
    url.includes("\n") ||
    url.includes("\0") ||
    url.includes("@") ||
    url.includes("\\")
  )
    return null;
  const trimmed = url.trim();
  if (!trimmed.toLowerCase().startsWith("https://")) return null;
  let parsed: URL;
  try {
    parsed = new URL(trimmed);
  } catch {
    return null;
  }
  if (parsed.protocol !== "https:" || parsed.username !== "" || parsed.password !== "")
    return null;
  return normalizeSiteHost(parsed.hostname);
}

export function windowSiteHost(
  win:
    | { pageOrigin?: string | null | undefined; anchorUrl?: string | null | undefined }
    | null
    | undefined
): string | null {
  if (!win) return null;
  return pageOriginHost(win.pageOrigin) ?? anchorUrlSiteHost(win.anchorUrl);
}

export function siteMuteCovers(muted: string, host: string): boolean {
  const cleanMuted = normalizeSiteHost(muted);
  const cleanHost = normalizeSiteHost(host);
  if (!cleanMuted || !cleanHost) return false;
  return (
    cleanHost === cleanMuted ||
    (PARENT_MUTABLE_HOSTS.has(cleanMuted) && cleanHost.endsWith(`.${cleanMuted}`))
  );
}

function hexVal(c: number): number {
  if (c >= 0x30 && c <= 0x39) return c - 0x30;
  if (c >= 0x41 && c <= 0x46) return c - 0x41 + 10;
  if (c >= 0x61 && c <= 0x66) return c - 0x61 + 10;
  return -1;
}

export function decodeAndValidateDocPath(rawPath: string): string | null {
  if (rawPath === "") return "";
  const n = rawPath.length;
  let out = "";
  let i = 0;
  while (i < n) {
    const b = rawPath.charCodeAt(i);
    if (b <= 0x20 || b === 0x7f || b === 0x5c) return null;
    if (b === 0x25) {
      if (i + 2 >= n) return null;
      const hi = hexVal(rawPath.charCodeAt(i + 1));
      const lo = hexVal(rawPath.charCodeAt(i + 2));
      if (hi < 0 || lo < 0) return null;
      const decoded = (hi << 4) | lo;
      if (decoded === 0x2f || decoded === 0x2e || decoded === 0x00 || decoded === 0x5c)
        return null;
      if (
        decoded >= 0x21 &&
        decoded <= 0x7e &&
        decoded !== 0x3f &&
        decoded !== 0x23 &&
        decoded !== 0x25
      ) {
        const lowerB = decoded >= 0x41 && decoded <= 0x5a ? decoded + 32 : decoded;
        out += String.fromCharCode(lowerB);
      } else {
        out += rawPath.slice(i, i + 3);
      }
      i += 3;
    } else {
      out += rawPath[i]!;
      i += 1;
    }
  }
  for (const seg of out.split("/")) {
    if (seg === "..") return null;
  }
  return out;
}

export function extractHttpsHostAndPath(
  urlOpt: string | null | undefined
): [string, string] | null {
  if (!urlOpt) return null;
  const raw = urlOpt.trim();
  if (
    raw.length > 2_048 ||
    raw.includes("@") ||
    raw.includes("\r") ||
    raw.includes("\n") ||
    raw.includes("\0")
  )
    return null;
  const lower = raw.toLowerCase();
  if (!lower.startsWith("https://")) return null;
  const rest = lower.slice(8);
  let authEnd = rest.length;
  for (let i = 0; i < rest.length; i++) {
    const c = rest.charCodeAt(i);
    if (c === 0x2f || c === 0x3f || c === 0x23) {
      authEnd = i;
      break;
    }
  }
  const authority = rest.slice(0, authEnd);
  if (authority === "" || authority.includes("\\")) return null;
  const colon = authority.indexOf(":");
  const host = colon >= 0 ? authority.slice(0, colon) : authority;
  if (!host || !isSiteHostname(host)) return null;
  if (colon >= 0) {
    const port = authority.slice(colon + 1);
    if (!/^\d{1,5}$/.test(port)) return null;
  }
  const afterAuth = rest.slice(authEnd);
  let rawPath = "";
  if (afterAuth.startsWith("/")) {
    let pathEnd = afterAuth.length;
    for (let i = 0; i < afterAuth.length; i++) {
      const c = afterAuth.charCodeAt(i);
      if (c === 0x3f || c === 0x23) {
        pathEnd = i;
        break;
      }
    }
    rawPath = afterAuth.slice(0, pathEnd);
  }
  const path = decodeAndValidateDocPath(rawPath);
  if (path === null) return null;
  return [host, path];
}

function isSuiteHost(host: string): boolean {
  return (
    host === "feishu.cn" ||
    host.endsWith(".feishu.cn") ||
    host === "larksuite.com" ||
    host.endsWith(".larksuite.com")
  );
}

function isSuiteDocPath(path: string): boolean {
  return SUITE_DOC_PATH_PREFIXES.some((prefix) => path.startsWith(prefix));
}

function isAllowedSuiteDocUrl(anchorUrl: string | null | undefined): boolean {
  const pair = extractHttpsHostAndPath(anchorUrl);
  if (!pair) return false;
  const [host, path] = pair;
  return isSuiteHost(host) && isSuiteDocPath(path);
}

export function isAllowedBrowserDocOrigin(
  pageOrigin: string | null | undefined,
  anchorUrl?: string | null | undefined
): boolean {
  const host = httpsOriginHost(pageOrigin);
  if (!host) return false;
  if (
    !ALLOWED_BROWSER_DOC_HOSTS.some(
      (allowed) => host === allowed || host.endsWith(`.${allowed}`)
    )
  )
    return false;
  if (isSuiteHost(host)) return isAllowedSuiteDocUrl(anchorUrl);
  if (anchorUrl != null && extractHttpsHostAndPath(anchorUrl) === null) return false;
  return true;
}

export const ALLOWED_COMPOSER_BUNDLE_IDS: ReadonlySet<string> = new Set([
  "com.apple.MobileSMS",
  "com.tinyspeck.slackmacgap",
  "com.hnc.Discord",
  "ru.keepcoder.Telegram",
  "org.telegram.desktop",
  "net.whatsapp.WhatsApp",
  "com.electron.lark",
  "com.larksuite.larkApp",
  "com.bytedance.macos.feishu",
  "com.larksuite.macos.lark",
  "com.tencent.xinWeChat",
  "com.microsoft.teams2",
  "org.whispersystems.signal-desktop",
  "com.tencent.qq",
  "com.alibaba.DingTalkMac",
  "com.apple.mail",
  "com.readdle.SparkDesktop",
  "com.microsoft.Outlook",
  "com.linear",
]);
// Native mail apps and Apple Notes may use WebKit AXWebArea editors.
export const MAIL_BUNDLE_IDS: ReadonlySet<string> = new Set([
  "com.apple.mail",
  "com.readdle.SparkDesktop",
  "com.microsoft.Outlook",
]);
export const WEB_AREA_COMPOSER_BUNDLE_IDS: ReadonlySet<string> = new Set([
  ...MAIL_BUNDLE_IDS,
  "com.apple.Notes",
]);
export const FULLSCREEN_WRITING_BUNDLE_IDS: ReadonlySet<string> = new Set([
  "notion.id",
  "md.obsidian",
]);
export function allowsFullscreenBundleId(bundleId: string): boolean {
  return (
    ALLOWED_COMPOSER_BUNDLE_IDS.has(bundleId) ||
    WEB_AREA_COMPOSER_BUNDLE_IDS.has(bundleId) ||
    FULLSCREEN_WRITING_BUNDLE_IDS.has(bundleId)
  );
}

const GOOGLE_DOCS_VIEW_ONLY_SEGMENTS = new Set([
  "present",
  "htmlpresent",
  "preview",
  "pub",
  "pubhtml",
  "htmlview",
  "embed",
]);

export function allowsFullscreenFocus(
  bundleId: string,
  window: SensorFocus["window"]
): boolean {
  if (allowsFullscreenBundleId(bundleId)) return true;
  if (!window || !BROWSER_BUNDLE_IDS.includes(bundleId)) return false;
  const host = httpsOriginHost(window.pageOrigin);
  if (!host || !isSiteHostname(host)) return false;
  const notion = host === "notion.so" || host === "www.notion.so";
  if (notion && !window.anchorUrl) return true;
  const pair = extractHttpsHostAndPath(window.anchorUrl);
  if (!pair) return false;
  const [anchorHost, path] = pair;
  if (anchorHost !== host) return false;
  if (notion) return true;
  if (isSuiteHost(host)) return !path.startsWith("/minutes/") && isSuiteDocPath(path);
  if (
    host !== "docs.google.com" ||
    !(
      path.startsWith("/document/") ||
      path.startsWith("/spreadsheets/") ||
      path.startsWith("/presentation/")
    )
  )
    return false;
  return !path
    .split("/")
    .some((segment) => GOOGLE_DOCS_VIEW_ONLY_SEGMENTS.has(segment));
}
export const NON_DRAFT_SUBROLES = new Set(["AXSearchField", "AXSecureTextField"]);
const EDITABLE_ROLES = new Set(["AXTextArea", "AXTextField"]);
const WEB_AREA_ROLE = "AXWebArea";

export const MIN_COMPOSER_WIDTH_PT = 140;
export const MIN_COMPOSER_HEIGHT_PT = 22;
export const TOP_CHROME_STRIP_PT = 72;
// A text area at least this tall is a multiline editor, not window chrome.
export const TALL_TEXT_AREA_PT = 100;
// A non-composer text area at least this tall takes the file card inside it.
export const INSIDE_TEXT_AREA_PT = 240;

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
  | "chrome_or_tiny_field"
  | "session_inactive"
  | "sensor_off";

export interface DeviceEnvironment {
  locked: boolean;
  sessionActive: boolean;
  screenSharing: boolean;
}

export function windowExcluded(pattern: string, title: string) {
  const needle = pattern.trim().toLowerCase();
  return needle !== "" && title.toLowerCase().includes(needle);
}

export interface VetoSettings {
  blockedAppBundleIds: readonly string[];
  blockedWindowPatterns: readonly string[];
}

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
  if (isBuiltInBlockedBundleId(app.bundleId)) return "blocked_app";
  if (settings.blockedAppBundleIds.includes(app.bundleId)) return "user_blocked_app";
  if (element.subrole === "AXSecureTextField" || element.role === "AXSecureTextField")
    return "secure_field";
  if (focus.window?.fullscreen && !allowsFullscreenFocus(app.bundleId, focus.window))
    return "fullscreen";
  const title = (focus.window?.title ?? "").toLowerCase();
  const origin = (focus.window?.pageOrigin ?? "").toLowerCase();
  if (PRIVATE_WINDOW_MARKERS.some((marker) => title.includes(marker)))
    return "private_window";
  if (
    settings.blockedWindowPatterns.some(
      (pattern) => windowExcluded(pattern, title) || windowExcluded(pattern, origin)
    )
  )
    return "user_blocked_window";
  if ((element.markedTextLength ?? 0) > 0) return "ime_composing";
  if (
    !element.editable ||
    !(
      EDITABLE_ROLES.has(element.role ?? "") ||
      (element.role === WEB_AREA_ROLE && WEB_AREA_COMPOSER_BUNDLE_IDS.has(app.bundleId))
    )
  )
    return "not_editable";
  if (NON_DRAFT_SUBROLES.has(element.subrole ?? "")) return "non_chat_field";
  if (BROWSER_BUNDLE_IDS.includes(app.bundleId) && element.role !== "AXTextArea")
    return "non_chat_field";

  const frame = element.frame;
  if (
    !frame ||
    frame.width < MIN_COMPOSER_WIDTH_PT ||
    frame.height < MIN_COMPOSER_HEIGHT_PT
  )
    return "chrome_or_tiny_field";
  const windowFrame = focus.window?.frame;
  if (
    windowFrame &&
    frame.y - windowFrame.y < TOP_CHROME_STRIP_PT &&
    !(
      (element.role === "AXTextArea" ||
        (element.role === WEB_AREA_ROLE &&
          WEB_AREA_COMPOSER_BUNDLE_IDS.has(app.bundleId))) &&
      frame.height >= TALL_TEXT_AREA_PT
    )
  )
    return "chrome_or_tiny_field";
  return null;
}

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
  if (isBuiltInBlockedBundleId(app.bundleId)) return true;
  if (settings.blockedAppBundleIds.includes(app.bundleId)) return true;
  if (focus.window?.fullscreen && !allowsFullscreenFocus(app.bundleId, focus.window))
    return true;
  const title = (focus.window?.title ?? "").toLowerCase();
  const origin = (focus.window?.pageOrigin ?? "").toLowerCase();
  if (PRIVATE_WINDOW_MARKERS.some((marker) => title.includes(marker))) return true;
  return settings.blockedWindowPatterns.some(
    (pattern) => windowExcluded(pattern, title) || windowExcluded(pattern, origin)
  );
}

export const STABLE_TEXT_MS = 250;
export const STABLE_TEXT_CJK_MS = 350;
export function stableTextDelayMs(focus: SensorFocus) {
  return focus.cjkInputSource && focus.element?.markedTextLength == null
    ? STABLE_TEXT_CJK_MS
    : STABLE_TEXT_MS;
}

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

export function scopeKey(
  focus: SensorFocus,
  authEpoch: number,
  contextEpoch: number,
  browserThread?: string
) {
  // Browser re-entry, tab switches and title changes share the same two-call allowance.
  if (browserThread) return shortHash(JSON.stringify([authEpoch, browserThread]));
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

export class ContextTracker {
  #epoch = 0;
  #last: { identity: string; text: string } | undefined;

  get epoch() {
    return this.#epoch;
  }

  #identityOf(focus: SensorFocus, threadKey?: string): string {
    return JSON.stringify([
      threadKey,
      focus.focusChangeEpoch,
      focus.elementHash,
      focus.app?.pid ?? null,
      focus.window?.windowId ?? null,
      focus.element?.role ?? null,
      focus.element?.subrole ?? null,
      normalizePeerOrTitle(focus.window?.title),
    ]);
  }

  matchesIdentity(focus: SensorFocus, threadKey?: string): boolean {
    return (
      this.#last !== undefined &&
      this.#last.identity === this.#identityOf(focus, threadKey)
    );
  }

  observe(focus: SensorFocus, threadKey?: string): boolean {
    const identity = this.#identityOf(focus, threadKey);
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

function normalizeText(text: string): string {
  return text
    .replace(/[\u2018\u2019\u201B\u02BC\uFF07]/g, "'")
    .replace(/[\u201C\u201D\uFF02]/g, '"')
    .replace(/[\u2010-\u2015\u2212]/g, "-");
}

export type LaneFEntry =
  | { kind: "length" }
  | { kind: "refused" }
  | { kind: "evaluate" };

export function laneFEntry(text: string, allowShort = false): LaneFEntry {
  const length = [...text.trim()].length;
  if ((!allowShort && length < MIN_TEXT_CHARS) || length > MAX_TEXT_CHARS)
    return { kind: "length" };
  if (hasHardRefusal(text)) return { kind: "refused" };
  return { kind: "evaluate" };
}

const CLAUSE = String.raw`[^，。！？；,!?;\n]`;
const REFUSED_SPAN = String.raw`[^，。！？；,!?;\n了]`;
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

const SEND_OR_FILE_CUE =
  /([先再重]?发|传|附|贴|分享|上传|转发|同步|给你看|看下|看看|看一下|甩你|转你|转给|这个|那个|这份|那份|这张|那张|这版|那版|文件|附件|截图|截屏|图片|照片|视频|录屏|录音|音频|文档|表格|幻灯片|压缩包|资料|导出|草稿|报告|方案|合同|报价|发票|清单|纪要|复盘|预算|简历|账单|\b(?:send|sent|attach|share|sharing|upload|here(?:'s|\s+is|\s+are)|take\s+a\s+look|check\s+(?:this|that|it|out)|look\s+at|file|attachment|screenshot|image|photo|picture|video|audio|recording|voice\s*memo|doc|deck|slide|sheet|spreadsheet|archive|export|draft|report|contract|invoice|resume|budget|pdf|ppt|docx?|xlsx?|csv|zip|png|jpe?g|mov|mp4)s?\b|(?<!\blook(?:s|ed|ing)?\s+)\bforward)/i;

export function hasSendOrFileCue(text: string) {
  return (
    SEND_OR_FILE_CUE.test(normalizeText(text)) ||
    parseFileMention(text).hasExplicitMention
  );
}

export function substance(text: string) {
  return text.replace(/[\p{P}\p{Z}\s]/gu, "");
}

const BENIGN_APPEND_CLAUSE_BREAK = /[，。！？；,!?;\n]/u;
const BENIGN_APPEND_MAX_CODE_POINTS = 12;

export function isBenignAppend(prevText: string, nextText: string): boolean {
  if (hasHardRefusal(nextText) || [...nextText.trim()].length > MAX_TEXT_CHARS)
    return false;
  const prevMention = parseFileMention(prevText);
  const nextMention = parseFileMention(nextText);
  if (
    prevMention.hasExplicitMention !== nextMention.hasExplicitMention ||
    prevMention.targets.length !== nextMention.targets.length ||
    !prevMention.targets.every((t, i) => t.name === nextMention.targets[i]?.name)
  )
    return false;
  if (hasSendOrFileCue(prevText) && !hasSendOrFileCue(nextText)) return false;
  if (substance(nextText) === substance(prevText)) return true;
  if (!nextText.startsWith(prevText) || prevText.trim().length === 0) return false;
  const suffix = nextText.slice(prevText.length);
  if (/[A-Za-z0-9_]$/.test(prevText) && /^[A-Za-z0-9_]/.test(suffix)) return false;
  if (
    BENIGN_APPEND_CLAUSE_BREAK.test(suffix) ||
    [...suffix.trim()].length > BENIGN_APPEND_MAX_CODE_POINTS
  )
    return false;
  return laneFEntry(nextText).kind === "evaluate";
}

export const MIN_TEXT_CHARS = 2;
export const MAX_TEXT_CHARS = 500;
// Keep bulk pasted text on the device (REQ-SENS-05).
export const BULK_PASTE_CHARS = 200;

export function looksLikeBulkPaste(previous: string, next: string) {
  return next.length - previous.length > BULK_PASTE_CHARS;
}

const PEM_PRIVATE_KEY_RE =
  /-----BEGIN [A-Z0-9 ]*PRIVATE KEY(?: BLOCK)?-----[\s\S]*?(?:-----END [A-Z0-9 ]*PRIVATE KEY(?: BLOCK)?-----|$)/gi;
const PEM_PRIVATE_KEY_HEADER_RE = /-----BEGIN [A-Z0-9 ]*PRIVATE KEY(?: BLOCK)?-----/i;
const URL_SENSITIVE_PARAM_RE =
  /([?&#](?:token|access_token|refresh_token|id_token|api_key|apikey|secret|client_secret|password|passwd|auth|sig|signature|session|session_id|jwt|code|x-amz-signature)=)([^&#\s"'<>)]+)/gi;
const CARD_CANDIDATE_RE = /(?<!\d)\d(?:[ -]?\d){12,18}(?!\d)/g;

const SECRET_PREFIX_REDACTIONS: [RegExp, string][] = [
  [/\b(?:sk|pk|rk)[-_](?:live|test|proj|ant)?[-_]?[A-Za-z0-9_-]{16,}\b/g, "[secret]"],
  [
    /\b(?:ghp|gho|ghu|ghs|ghr|github_pat|xox[abpr]|AKIA|ASIA)[A-Za-z0-9_-]{12,}\b/g,
    "[secret]",
  ],
  [/\bglpat-[A-Za-z0-9_-]{12,}\b/g, "[secret]"],
  [/\bnpm_[A-Za-z0-9]{16,}\b/g, "[secret]"],
  [/\bAIza[0-9A-Za-z_-]{20,}\b/g, "[secret]"],
  [/\bya29\.[0-9A-Za-z_-]{16,}\b/g, "[secret]"],
  [/\bhf_[A-Za-z0-9]{16,}\b/g, "[secret]"],
  [/\bwhsec_[A-Za-z0-9+/=_-]{16,}(?![A-Za-z0-9+/=_-])/g, "[secret]"],
  [/\bSG\.[A-Za-z0-9_-]{16,}\.[A-Za-z0-9_-]{16,}\b/g, "[secret]"],
];

const PRE_CARD_REDACTIONS: [RegExp, string][] = [
  [/[\w.+-]+@[\w-]+(\.[\w-]+)+/g, "[email]"],
  [/\b(?:Bearer\s+)[\w\-.~+/]+=*/gi, "[token]"],
  [/\beyJ[\w-]{8,}\.[\w-]{8,}\.[\w-]{8,}\b/g, "[token]"],
  ...SECRET_PREFIX_REDACTIONS,
];

const POST_CARD_REDACTIONS: [RegExp, string][] = [
  [/\b[A-Fa-f0-9]{32,}\b/g, "[secret]"],
  [/\b[A-Za-z0-9+/_-]{40,}={0,2}/g, "[secret]"],
  [/(?:\+?\d[\d\s-]{8,}\d)/g, "[phone]"],
];

const RESIDUAL_SECRET_PATTERNS: RegExp[] = [
  PEM_PRIVATE_KEY_HEADER_RE,
  /\b(?:Bearer\s+)[\w\-.~+/]+=*/i,
  /\beyJ[\w-]{8,}\.[\w-]{8,}\.[\w-]{8,}\b/,
  ...SECRET_PREFIX_REDACTIONS.map(
    ([re]) => new RegExp(re.source, re.flags.replace(/g/g, ""))
  ),
];

function passesLuhn(digits: string): boolean {
  if (digits.length < 13 || digits.length > 19) return false;
  let sum = 0;
  let doubleDigit = false;
  for (let i = digits.length - 1; i >= 0; i--) {
    let d = digits.charCodeAt(i) - 48;
    if (d < 0 || d > 9) return false;
    if (doubleDigit) {
      d *= 2;
      if (d > 9) d -= 9;
    }
    sum += d;
    doubleDigit = !doubleDigit;
  }
  return sum % 10 === 0;
}

export function hasResidualSecret(text: string): boolean {
  for (const re of RESIDUAL_SECRET_PATTERNS) {
    if (re.test(text)) return true;
  }
  URL_SENSITIVE_PARAM_RE.lastIndex = 0;
  let urlMatch: RegExpExecArray | null;
  while ((urlMatch = URL_SENSITIVE_PARAM_RE.exec(text)) !== null) {
    if (urlMatch[2] !== "[secret]") return true;
  }
  CARD_CANDIDATE_RE.lastIndex = 0;
  let cardMatch: RegExpExecArray | null;
  while ((cardMatch = CARD_CANDIDATE_RE.exec(text)) !== null) {
    const digits = cardMatch[0].replace(/[ -]/g, "");
    if (passesLuhn(digits)) return true;
  }
  return false;
}

export type RedactionResult =
  | { ok: true; text: string; redactionsCount: number }
  | { ok: false; reason: "redaction_failed" | "residual_secret" };

function runRedactionPasses(text: string): { text: string; redactionsCount: number } {
  let out = text;
  let redactionsCount = 0;

  out = out.replace(PEM_PRIVATE_KEY_RE, () => {
    redactionsCount += 1;
    return "[secret]";
  });

  out = out.replace(URL_SENSITIVE_PARAM_RE, (match, prefix: string, value: string) => {
    if (value === "[secret]") return match;
    redactionsCount += 1;
    return `${prefix}[secret]`;
  });

  for (const [pattern, replacement] of PRE_CARD_REDACTIONS) {
    out = out.replace(pattern, () => {
      redactionsCount += 1;
      return replacement;
    });
  }

  out = out.replace(CARD_CANDIDATE_RE, (match) => {
    const digits = match.replace(/[ -]/g, "");
    if (!passesLuhn(digits)) return match;
    redactionsCount += 1;
    return "[card]";
  });

  for (const [pattern, replacement] of POST_CARD_REDACTIONS) {
    out = out.replace(pattern, () => {
      redactionsCount += 1;
      return replacement;
    });
  }

  return { text: out, redactionsCount };
}

export function redactSensitiveTextSafe(
  text: string,
  opts?: { transform?: (s: string) => { text: string; redactionsCount: number } }
): RedactionResult {
  try {
    if (typeof text !== "string") {
      return { ok: false, reason: "redaction_failed" };
    }
    const { text: out, redactionsCount } = opts?.transform
      ? opts.transform(text)
      : runRedactionPasses(text);
    if (hasResidualSecret(out)) {
      return { ok: false, reason: "residual_secret" };
    }
    return { ok: true, text: out, redactionsCount };
  } catch {
    return { ok: false, reason: "redaction_failed" };
  }
}

function trimTruncatedTrailingUrlParam(clipped: string): string {
  URL_SENSITIVE_PARAM_RE.lastIndex = 0;
  let match: RegExpExecArray | null;
  while ((match = URL_SENSITIVE_PARAM_RE.exec(clipped)) !== null) {
    if (match.index + match[0].length === clipped.length && match[2] !== "[secret]") {
      return clipped.slice(0, match.index);
    }
  }
  return clipped;
}

export function redactOutboundTextSafe(
  text: string,
  opts?: { transform?: (s: string) => { text: string; redactionsCount: number } }
): RedactionResult {
  const res = redactSensitiveTextSafe(text, opts);
  if (!res.ok) return res;
  const chars = [...res.text];
  const clipped =
    chars.length > MAX_TEXT_CHARS
      ? trimTruncatedTrailingUrlParam(chars.slice(0, MAX_TEXT_CHARS).join(""))
      : res.text;
  if (hasResidualSecret(clipped)) {
    return { ok: false, reason: "residual_secret" };
  }
  return { ok: true, text: clipped, redactionsCount: res.redactionsCount };
}

export function redactOutboundText(text: string) {
  const res = redactOutboundTextSafe(text);
  return res.ok ? res.text : "";
}

export function redactSensitiveText(text: string) {
  const res = redactSensitiveTextSafe(text);
  return res.ok ? res.text : "";
}
