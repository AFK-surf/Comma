// Quick CUA's local way: a request that only opens one app installed on this Mac ("open Safari", "打开微信") runs
// `open -a` here, with no call. Anything more, a name no `.app` directory (or link to one) in `DIRS` or more than one
// answers (with or without its last mark, or by an alias), or any name while a folder cannot be read goes to the Router.
// A request that only opens one web address ("open github.com", "打开 https://linear.app") and names no installed app
// runs `open -u` with it: `http:` or `https:` only (a bare domain gets `https://`), one word of printable ASCII, not a
// question, no credentials, no steps.
// Bounds: apps are read (one level, ~2 ms) only for a request to open one; one `open` at a time, `OPEN_TIMEOUT_MS`.
import { execFile } from "node:child_process";
import { readdir, stat } from "node:fs/promises";
import { homedir } from "node:os";
import { join } from "node:path";

const OPEN_TIMEOUT_MS = 5_000;
const DIRS = [
  "/Applications",
  "/System/Applications",
  "/System/Applications/Utilities",
  join(homedir(), "Applications"),
];
const FINDER = "/System/Library/CoreServices/Finder.app";
export const CONNECTOR =
  /^(?:再帮我|然后|接着|再|那|请|帮我|顺便|(?:and then|then|now|please)(?=[\s,，]))\s*[,，]?\s*/iu;
const VERB =
  /^(?:(?:open|launch|switch to|back to)\s+|(?:打开|启动|切换到|切到|切回)\s*)(.+)$/iu;
/** Strict whole-sentence local system volume/mute patterns (no app names, no compound clauses). */
const VOLUME_MUTE =
  /^(?:静音|系统静音|关掉声音|关闭声音|mute|mute volume|mute audio|mute sound|mute system(?: volume| audio)?)$/iu;
const VOLUME_UNMUTE =
  /^(?:取消静音|解除静音|打开声音|开启声音|恢复声音|unmute|unmute volume|unmute audio|unmute sound|unmute system(?: volume| audio)?)$/iu;
const VOLUME_UP =
  /^(?:音量调大|调大音量|声音调大|调大声音|加大音量|增大音量|音量加大|音量加|volume up|turn(?: the)? volume up|increase(?: the)? volume|louder)$/iu;
const VOLUME_DOWN =
  /^(?:音量调小|调小音量|声音调小|调小声音|减小音量|降低音量|音量减小|音量减|volume down|turn(?: the)? volume down|decrease(?: the)? volume|quieter)$/iu;
const VOLUME_MAX =
  /^(?:最大音量|音量调到最大|音量最大|声音调到最大|max volume|maximum volume|full volume|set(?: the)? volume to max(?:imum)?)$/iu;
const VOLUME_MIN =
  /^(?:最小音量|音量调到最小|音量最小|声音调到最小|min volume|minimum volume|set(?: the)? volume to min(?:imum)?)$/iu;
const VOLUME_SET_ZH =
  /^(?:(?:把)?(?:系统)?(?:音量|声音)调到|将(?:系统)?(?:音量|声音)调到|设置(?:系统)?音量(?:为|到))\s*(\d{1,3})\s*%?$/iu;
const VOLUME_SET_EN =
  /^(?:set(?: the)?(?: system)? volume to|volume(?: to)?)\s*(\d{1,3})\s*%?$/iu;
/** More than one app's name: steps, links, paths, arguments or quotes. Whitespace-delimited connectors so dotted names like `foo.to` stay eligible for installed-app lookup. */
const MORE =
  /(?:^|\s)(?:and|then|to|for)(?:\s|$)|然后|并|再|https?:|[,，、;；?？/\\"'“”‘’]/iu;
/** Other names of apps, lower case: each still opens only an app installed under its real name. */
const ALIASES: Readonly<Record<string, string>> = {
  微信: "WeChat",
  终端: "Terminal",
  访达: "Finder",
  备忘录: "Notes",
  日历: "Calendar",
  系统设置: "System Settings",
  设置: "System Settings",
  活动监视器: "Activity Monitor",
  浏览器: "Google Chrome",
  谷歌浏览器: "Google Chrome",
  chrome: "Google Chrome",
  飞书: "Lark",
  钉钉: "DingTalk",
  企业微信: "WeCom",
  音乐: "Music",
  邮件: "Mail",
  照片: "Photos",
  计算器: "Calculator",
  预览: "Preview",
  信息: "Messages",
  短信: "Messages",
  地图: "Maps",
  提醒事项: "Reminders",
  vscode: "Visual Studio Code",
  "vs code": "Visual Studio Code",
  cursor: "Cursor",
  slack: "Slack",
  spotify: "Spotify",
  figma: "Figma",
  notion: "Notion",
  linear: "Linear",
  arc: "Arc",
  safari: "Safari",
};
/** A host name with a top-level domain, an optional port, and an optional path, query or fragment. */
const DOMAIN =
  /^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}(?::\d{1,5})?(?:[/?#]\S*)?$/iu;
/** Steps or quotes in a web address request. */
const URL_MORE = /然后|并|再|[\s,，、;；"'“”‘’\\<>]/u;
/** An address written as one: printable ASCII only, so words in another language go to the Router. */
const URL_CHARS = /^[\x21-\x7E]+$/u;

export type LocalVolumeAction =
  | { readonly kind: "mute"; readonly muted: boolean }
  | { readonly kind: "step"; readonly delta: 10 | -10 }
  | { readonly kind: "set"; readonly percent: number };

/** An app installed here, a web address (`url`), or a system volume command (`volume`). */
export interface LocalApp {
  readonly name: string;
  /** The `.app` bundle, the `http:` or `https:` address when `url`, or empty when `volume`. */
  readonly path: string;
  readonly url?: boolean;
  readonly volume?: LocalVolumeAction;
}

export interface QuickCuaLocal {
  /** The one installed app, or web address, `text` only asks to open, or null. */
  match(text: string): Promise<LocalApp | null>;
  open(app: LocalApp): Promise<void>;
}

/** The names, lower case, of the one app `text` only asks to open, or null. */
export function askedApp(text: string): string[] | null {
  const asked = VERB.exec(text.trim().replace(CONNECTOR, ""))?.[1]?.trim();
  const bare = asked?.replace(/[.。!！]+$/u, "").trim();
  if (!asked || !bare || MORE.test(asked)) return null;
  const names = [
    asked,
    bare,
    ALIASES[asked.toLowerCase()],
    ALIASES[bare.toLowerCase()],
  ].flatMap((name) => (name ? [name.replace(/\.app$/iu, "").toLowerCase()] : []));
  return [...new Set(names)];
}

/** The one `http:` or `https:` address `text` only asks to open, or null: never another scheme, steps or spaces. */
export function askedUrl(text: string): string | null {
  const said = VERB.exec(text.trim().replace(CONNECTOR, ""))?.[1]?.trim();
  // A question about an address is for the Router.
  if (!said || /[?？]$/u.test(said)) return null;
  const asked = said.replace(/[.。!！]+$/u, "");
  if (!asked || URL_MORE.test(asked) || !URL_CHARS.test(asked)) return null;
  const written = /^https?:\/\//iu.test(asked)
    ? asked
    : DOMAIN.test(asked)
      ? `https://${asked}`
      : null;
  if (!written) return null;
  try {
    const url = new URL(written);
    if (url.protocol !== "http:" && url.protocol !== "https:") return null;
    if (!url.hostname.includes(".") || url.username || url.password) return null;
    return url.href;
  } catch {
    return null;
  }
}

/** A strict whole-sentence system volume or mute command, or null (app-scoped or compound requests go to Router). */
export function askedVolume(
  text: string
): { readonly name: string; readonly action: LocalVolumeAction } | null {
  const trimmed = text.trim().replace(CONNECTOR, "");
  if (!trimmed || /[?？]$/u.test(trimmed)) return null;
  const bare = trimmed.replace(/[.。!！]+$/u, "").trim();
  if (!bare) return null;
  if (VOLUME_MUTE.test(bare))
    return { name: "Mute", action: { kind: "mute", muted: true } };
  if (VOLUME_UNMUTE.test(bare))
    return { name: "Unmute", action: { kind: "mute", muted: false } };
  if (VOLUME_UP.test(bare))
    return { name: "Volume", action: { kind: "step", delta: 10 } };
  if (VOLUME_DOWN.test(bare))
    return { name: "Volume", action: { kind: "step", delta: -10 } };
  if (VOLUME_MAX.test(bare))
    return { name: "Volume 100%", action: { kind: "set", percent: 100 } };
  if (VOLUME_MIN.test(bare))
    return { name: "Volume 0%", action: { kind: "set", percent: 0 } };
  const setMatch = VOLUME_SET_ZH.exec(bare) ?? VOLUME_SET_EN.exec(bare);
  if (setMatch) {
    const percent = Number.parseInt(setMatch[1]!, 10);
    if (Number.isInteger(percent) && percent >= 0 && percent <= 100) {
      return { name: `Volume ${percent}%`, action: { kind: "set", percent } };
    }
  }
  return null;
}

function volumeScript(action: LocalVolumeAction): string {
  switch (action.kind) {
    case "mute":
      return action.muted
        ? "set volume with output muted"
        : "set volume without output muted";
    case "set":
      return action.percent === 0
        ? "set volume output volume 0"
        : `set volume output volume ${action.percent} without output muted`;
    case "step":
      return action.delta > 0
        ? "set v to output volume of (get volume settings)\nif v > 90 then\nset volume output volume 100 without output muted\nelse\nset volume output volume (v + 10) without output muted\nend if"
        : "set v to output volume of (get volume settings)\nif v < 10 then\nset volume output volume 0\nelse\nset volume output volume (v - 10)\nend if";
  }
}

export function localApps(
  options: {
    dirs?: readonly string[];
    extra?: readonly string[];
    run?: (file: string, args: readonly string[]) => Promise<void>;
    stat?: (path: string) => Promise<{ isDirectory(): boolean }>;
  } = {}
): QuickCuaLocal {
  const { dirs = DIRS, extra = [FINDER], run = openFile, stat: look = stat } = options;
  return {
    async match(text) {
      const volume = askedVolume(text);
      if (volume) return { name: volume.name, path: "", volume: volume.action };
      const names = askedApp(text);
      if (names) {
        const apps = await installed(dirs, extra, look).catch(() => null);
        // Folder read error: fail over to the Router rather than guessing a URL.
        if (apps === null) return null;
        const paths = [...new Set(names.flatMap((name) => apps.get(name) ?? []))];
        if (paths.length === 1) {
          const path = paths[0]!;
          return { name: path.slice(path.lastIndexOf("/") + 1, -".app".length), path };
        }
        // Ambiguous installed apps: hand to the Router rather than opening as a URL.
        if (paths.length > 1) return null;
      }
      // An installed app of that name wins; otherwise it may be a web address.
      const url = askedUrl(text);
      return url ? { name: new URL(url).hostname, path: url, url: true } : null;
    },
    open: async (app) =>
      app.volume
        ? await run("/usr/bin/osascript", ["-e", volumeScript(app.volume)])
        : await run("/usr/bin/open", app.url ? ["-u", app.path] : ["-a", app.path]),
  };
}

/** The `.app` directories in `dirs` (one level) and `extra`, by lower-case name. Throws when a folder cannot be read. */
async function installed(
  dirs: readonly string[],
  extra: readonly string[],
  look: (path: string) => Promise<{ isDirectory(): boolean }>
) {
  const listed = await Promise.all(
    dirs.map(async (dir) =>
      (await readdir(dir).catch((error) => absentDir<string[]>(error, []))).map(
        (entry) => join(dir, entry)
      )
    )
  );
  const bundles = [...listed.flat(), ...extra].filter((path) => path.endsWith(".app"));
  const apps = await Promise.all(
    bundles.map((path) =>
      look(path).then(
        (found) => found.isDirectory(),
        (error) => absentEntry(error, false)
      )
    )
  );
  const index = new Map<string, string[]>();
  for (const [i, path] of bundles.entries()) {
    if (!apps[i]) continue;
    const name = path.slice(path.lastIndexOf("/") + 1, -".app".length).toLowerCase();
    index.set(name, [...(index.get(name) ?? []), path]);
  }
  return index;
}

/** `none` only when an optional Applications folder does not exist (`ENOENT`); `ENOTDIR`/`EACCES`/etc. fail the read. */
function absentDir<T>(error: unknown, none: T): T {
  const code = (error as { code?: unknown } | null)?.code;
  if (code === "ENOENT") return none;
  throw error;
}

/** `none` when an entry inside a folder is missing or a broken link; permission/IO errors fail the read. */
function absentEntry<T>(error: unknown, none: T): T {
  const code = (error as { code?: unknown } | null)?.code;
  if (code === "ENOENT" || code === "ENOTDIR" || code === "ELOOP") return none;
  throw error;
}

function openFile(file: string, args: readonly string[]): Promise<void> {
  return new Promise((resolve, reject) => {
    execFile(file, args, { timeout: OPEN_TIMEOUT_MS }, (error) =>
      error ? reject(error) : resolve()
    );
  });
}
