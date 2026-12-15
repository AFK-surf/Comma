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
const VERB = /^(?:(?:open|launch|switch to)\s+|(?:打开|启动|切换到|切到)\s*)(.+)$/iu;
/** More than one app's name: steps, links, paths, arguments or quotes. */
const MORE = /\b(?:and|then|to|for)\b|然后|并|再|https?:|[,，、;；?？/\\"'“”‘’]/iu;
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

/** An app installed here, or a web address (`url`), that a request only asks to open. */
export interface LocalApp {
  readonly name: string;
  /** The `.app` bundle, or the `http:` or `https:` address when `url`. */
  readonly path: string;
  readonly url?: boolean;
}

export interface QuickCuaLocal {
  /** The one installed app, or web address, `text` only asks to open, or null. */
  match(text: string): Promise<LocalApp | null>;
  open(app: LocalApp): Promise<void>;
}

/** The names, lower case, of the one app `text` only asks to open, or null. */
export function askedApp(text: string): string[] | null {
  const asked = VERB.exec(text.trim())?.[1]?.trim();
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
  const said = VERB.exec(text.trim())?.[1]?.trim();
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
      const names = askedApp(text);
      if (names) {
        const apps = await installed(dirs, extra, look).catch(() => null);
        const paths = [...new Set(names.flatMap((name) => apps?.get(name) ?? []))];
        if (paths.length === 1) {
          const path = paths[0]!;
          return { name: path.slice(path.lastIndexOf("/") + 1, -".app".length), path };
        }
      }
      // An installed app of that name wins; otherwise it may be a web address.
      const url = askedUrl(text);
      return url ? { name: new URL(url).hostname, path: url, url: true } : null;
    },
    open: async (app) =>
      await run("/usr/bin/open", app.url ? ["-u", app.path] : ["-a", app.path]),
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
      (await readdir(dir).catch((error) => absent<string[]>(error, []))).map((entry) =>
        join(dir, entry)
      )
    )
  );
  const bundles = [...listed.flat(), ...extra].filter((path) => path.endsWith(".app"));
  const apps = await Promise.all(
    bundles.map((path) =>
      look(path).then(
        (found) => found.isDirectory(),
        (error) => absent(error, false)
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

/** `none` when `error` says the path is not there; any other error (no permission) fails the whole read. */
function absent<T>(error: unknown, none: T): T {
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
