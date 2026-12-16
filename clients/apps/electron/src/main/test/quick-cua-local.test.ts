import { chmod, mkdir, mkdtemp, rm, symlink, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import { askedApp, askedUrl, localApps } from "../quick-cua-local";

describe("Quick CUA's local way", () => {
  let root: string | undefined;
  afterEach(async () => {
    if (!root) return;
    await chmod(join(root, "Locked"), 0o755).catch(() => undefined);
    await rm(root, { recursive: true, force: true });
  });

  async function apps(layout: Record<string, string[]>) {
    root = await mkdtemp(join(tmpdir(), "comma-quick-cua-local-"));
    const dirs: string[] = [];
    for (const [dir, bundles] of Object.entries(layout)) {
      dirs.push(join(root, dir));
      await mkdir(join(root, dir), { recursive: true });
      for (const bundle of bundles) await mkdir(join(root, dir, bundle));
    }
    const runs: string[][] = [];
    const local = localApps({
      dirs,
      extra: [],
      run: async (file, args) => {
        runs.push([file, ...args]);
      },
    });
    return { local, runs, dir: root };
  }

  it("accepts one connector before a complete local command", async () => {
    const { local } = await apps({ Applications: ["Slack.app", "WeChat.app"] });
    expect(await local.match("然后打开 slack.")).toMatchObject({ name: "Slack" });
    expect(await local.match("打开微信")).toMatchObject({ name: "WeChat" });
    expect(await local.match("再帮我，静音")).toHaveProperty("volume");
    expect(await local.match("And then, open example.org")).toHaveProperty("url");
    for (const text of [
      "然后打开 Slack 看消息",
      "然后打开 Slack 看看 #watercooler",
      "然后再打开 Slack",
      "please then mute",
      "nowmute",
    ]) {
      expect(await local.match(text)).toBeNull();
    }
  });

  it("takes only a request to open one app", () => {
    expect(askedApp("Open Safari")).toEqual(["safari"]);
    expect(askedApp(" switch to Activity Monitor! ")).toEqual([
      "activity monitor!",
      "activity monitor",
    ]);
    expect(askedApp("打开微信。")).toEqual(["微信。", "微信", "wechat"]);
    expect(askedApp("切到 终端")).toEqual(["终端", "terminal"]);
    // Common other names, in any case: each still opens only the app installed under its real name.
    expect(askedApp("打开浏览器")).toEqual(["浏览器", "google chrome"]);
    expect(askedApp("open VS Code")).toEqual(["vs code", "visual studio code"]);
    expect(askedApp("打开飞书")).toEqual(["飞书", "lark"]);
    for (const more of [
      "open Safari and search flights",
      "打开微信并给张三发消息",
      "open Notes then write a list",
      "open https://example.com",
      "open ~/Documents/a.txt",
      "launch Safari, Mail",
      "open Safari for me",
      "what is Safari",
    ])
      expect(askedApp(more)).toBeNull();
  });

  it("opens the one installed app named, and leaves names it cannot settle to the Router", async () => {
    const { local, runs, dir } = await apps({
      Applications: [
        "Safari.app",
        "WeChat.app",
        "Twin.app",
        "Project.app",
        "Project!.app",
      ],
      User: ["Twin.app", "微信.app"],
    });
    await writeFile(join(dir, "Applications/Fake.app"), "");
    await symlink(join(dir, "Applications/Safari.app"), join(dir, "User/Browser.app"));
    await symlink(join(dir, "Gone.app"), join(dir, "User/Gone.app"));

    const safari = await local.match("open Safari");
    expect(safari).toEqual({
      name: "Safari",
      path: join(dir, "Applications/Safari.app"),
    });
    await local.open(safari!);
    expect(runs).toEqual([
      ["/usr/bin/open", "-a", join(dir, "Applications/Safari.app")],
    ]);
    // A link to an app is one.
    expect((await local.match("open Browser"))?.path).toBe(
      join(dir, "User/Browser.app")
    );

    // Not installed, installed twice, answered by two names, not an app, or a broken link.
    for (const text of [
      "open Xcode",
      "open Twin",
      "打开微信",
      "open Project!",
      "open Fake",
      "open Gone",
      "打开浏览器",
    ])
      expect(await local.match(text)).toBeNull();

    // An app installed since is seen at once.
    await mkdir(join(dir, "Applications/Xcode.app"));
    expect((await local.match("open Xcode"))?.name).toBe("Xcode");
  });

  it("takes only a request to open one http or https address", () => {
    expect(askedUrl("open github.com")).toBe("https://github.com/");
    expect(askedUrl("打开 https://linear.app")).toBe("https://linear.app/");
    expect(askedUrl("open docs.google.com/foo?x=1.")).toBe(
      "https://docs.google.com/foo?x=1"
    );
    expect(askedUrl("Open http://example.com:8080/a")).toBe(
      "http://example.com:8080/a"
    );
    for (const not of [
      "open javascript:alert(1)",
      "open file:///etc/passwd",
      "open data:text/html,hi",
      "open ftp://example.com",
      "open https://user:pw@example.com",
      "open github.com and search",
      "open github.com/a b",
      "打开 github.com然后登录",
      "open localhost",
      "open Safari",
      "what is github.com",
      // A question, or words in another language after the address, go to the Router.
      "打开 example.com?",
      "open example.com？",
      "打开 example.com/帮我看看今天的天气",
    ])
      expect(askedUrl(not)).toBeNull();
  });

  it("opens an address with open -u when no installed app has that name", async () => {
    const { local, runs } = await apps({ Applications: ["Linear.app"] });
    const site = await local.match("open github.com");
    expect(site).toEqual({
      name: "github.com",
      path: "https://github.com/",
      url: true,
    });
    await local.open(site!);
    expect(runs).toEqual([["/usr/bin/open", "-u", "https://github.com/"]]);
    // A name an installed app answers stays the app's.
    expect((await local.match("open linear.app"))?.url).toBeUndefined();
    expect(await local.match("open javascript:alert(1)")).toBeNull();
  });

  it("opens nothing while a folder cannot be read", async () => {
    const { local, dir } = await apps({ Applications: ["Safari.app"], Locked: [] });
    await chmod(join(dir, "Locked"), 0o000);
    expect(await local.match("open Safari")).toBeNull();
    await chmod(join(dir, "Locked"), 0o755);
    expect(await local.match("open Safari")).not.toBeNull();
  });

  it("opens nothing while an app cannot be looked at", async () => {
    root = await mkdtemp(join(tmpdir(), "comma-quick-cua-local-"));
    for (const dir of ["A", "B"])
      await mkdir(join(root, dir, "Same.app"), { recursive: true });
    const local = localApps({
      dirs: [join(root, "A"), join(root, "B")],
      extra: [],
      run: async () => undefined,
      // B's app cannot be looked at: A's is not known to be the only one.
      stat: async (path) => {
        if (path.includes("/B/"))
          throw Object.assign(new Error("Permission denied"), { code: "EACCES" });
        return { isDirectory: () => true };
      },
    });
    expect(await local.match("open Same")).toBeNull();
  });

  it("supports back to / 切回 and never falls through to URL on ambiguous apps or folder read errors", async () => {
    const { local, dir } = await apps({
      A: ["linear.app", "foo.to.app", "Safari.app"],
      B: ["linear.app", "foo.to.app"],
      Locked: [],
    });
    expect(await local.match("back to Safari")).toMatchObject({ name: "Safari" });
    expect(await local.match("切回 Safari")).toMatchObject({ name: "Safari" });
    // Two linear.app or foo.to.app bundles: ambiguous, must return null instead of opening as URL.
    expect(await local.match("open linear.app")).toBeNull();
    expect(await local.match("open foo.to")).toBeNull();

    // Unreadable folder (EACCES): must return null instead of opening https://github.com/ as a URL.
    await chmod(join(dir, "Locked"), 0o000);
    expect(await local.match("open github.com")).toBeNull();
    await chmod(join(dir, "Locked"), 0o755);

    // ENOTDIR on a configured dir path is a real read error, not an absent folder.
    const notADir = join(dir, "not-a-dir");
    await writeFile(notADir, "file");
    const brokenDirLocal = localApps({
      dirs: [notADir],
      extra: [],
      run: async () => undefined,
    });
    expect(await brokenDirLocal.match("open github.com")).toBeNull();
  });

  it("handles strict whole-sentence system volume/mute locally via StandardAdditions osascript and rejects app-scoped or compound requests", async () => {
    const { local, runs } = await apps({ Applications: ["Spotify.app"] });

    for (const [phrase, expectedFragment] of [
      ["静音", "set volume with output muted"],
      ["取消静音", "set volume without output muted"],
      ["mute", "set volume with output muted"],
      ["unmute", "set volume without output muted"],
      ["音量调大", "output volume of (get volume settings)"],
      ["volume down", "output volume of (get volume settings)"],
      ["最大音量", "set volume output volume 100"],
      ["最小音量", "set volume output volume 0"],
      ["音量调到 35%", "set volume output volume 35"],
      ["set volume to 60%", "set volume output volume 60"],
    ] as const) {
      const matched = await local.match(phrase);
      expect(matched?.volume, phrase).toBeDefined();
      runs.length = 0;
      await local.open(matched!);
      expect(runs).toHaveLength(1);
      expect(runs[0]?.[0]).toBe("/usr/bin/osascript");
      expect(runs[0]?.[1]).toBe("-e");
      expect(runs[0]?.[2]).toContain(expectedFragment);
      expect(runs[0]?.[2]).not.toContain("System Events");
    }

    // App-scoped, out-of-range, question, or compound requests must go to Router.
    for (const rejected of [
      "把 Spotify 音量调小",
      "turn Spotify volume down",
      "静音然后打开微信",
      "mute and open Safari",
      "set volume to 150%",
      "静音吗？",
    ]) {
      expect(await local.match(rejected), rejected).toBeNull();
    }
  });
});
