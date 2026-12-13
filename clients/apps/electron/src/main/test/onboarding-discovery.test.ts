import { mkdir, mkdtemp, rm, utimes, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { afterEach, describe, expect, it, vi } from "vitest";
import {
  extractRemoteHost,
  scanComputerContext,
  startOnboardingDiscovery,
} from "../modules/onboarding-discovery";

const flush = async () => {
  for (let i = 0; i < 6; i += 1) await Promise.resolve();
};

describe("onboarding-discovery", () => {
  const tempDirs: string[] = [];

  afterEach(async () => {
    for (const dir of tempDirs.splice(0)) {
      await rm(dir, { recursive: true, force: true });
    }
  });

  it("extracts remote host while stripping credentials and paths", () => {
    expect(extractRemoteHost("git@github.com:AFK-surf/Cue.git")).toBe("github.com");
    expect(extractRemoteHost("https://user:ghp_secret@github.com/org/repo.git")).toBe(
      "github.com"
    );
    expect(extractRemoteHost("https://gitlab.internal.example/team/app.git")).toBe(
      "gitlab.internal.example"
    );
    expect(extractRemoteHost("")).toBeNull();
  });

  it("scans installed apps, active git repos, and filters sensitive or stale docs", async () => {
    const root = await mkdtemp(path.join(os.tmpdir(), "comma-onboard-scan-"));
    tempDirs.push(root);

    const appsDir = path.join(root, "Applications");
    const projectsDir = path.join(root, "Projects");
    const docsDir = path.join(root, "Desktop");
    await mkdir(appsDir, { recursive: true });
    await mkdir(path.join(projectsDir, "my-saas-app", ".git"), { recursive: true });
    await mkdir(docsDir, { recursive: true });

    await mkdir(path.join(appsDir, "Slack.app"));
    await mkdir(path.join(appsDir, "Linear.app"));
    await mkdir(path.join(appsDir, "RandomGame.app"));

    await writeFile(
      path.join(projectsDir, "my-saas-app", ".git", "HEAD"),
      "ref: refs/heads/feat/billing\n"
    );
    await writeFile(
      path.join(projectsDir, "my-saas-app", ".git", "config"),
      '[remote "origin"]\n\turl = https://token@github.com/acme/my-saas-app.git\n'
    );

    const nowMs = Date.UTC(2026, 10, 25, 12, 0, 0);
    const recentDoc = path.join(docsDir, "Q4-Launch-Plan.pdf");
    const sensitiveDoc = path.join(docsDir, "bank-passwords.txt");
    const staleDoc = path.join(docsDir, "old-notes.md");

    await writeFile(recentDoc, "never read");
    await writeFile(sensitiveDoc, "never read");
    await writeFile(staleDoc, "never read");

    const recentDate = new Date(nowMs - 3600 * 1000);
    const staleDate = new Date(nowMs - 14 * 24 * 3600 * 1000);
    await utimes(recentDoc, recentDate, recentDate);
    await utimes(sensitiveDoc, recentDate, recentDate);
    await utimes(staleDoc, staleDate, staleDate);

    const snapshot = await scanComputerContext({
      homeDir: root,
      appDirs: [appsDir],
      projectRoots: [projectsDir],
      docDirs: [docsDir],
      nowMs,
      platform: "darwin",
      hostname: "Alex-MacBook-Pro.local",
    });

    expect(snapshot.deviceName).toBe("Alex-MacBook-Pro");
    expect(snapshot.platform).toBe("macos");
    expect(snapshot.installedApps).toEqual(expect.arrayContaining(["slack", "linear"]));
    expect(snapshot.installedApps).not.toContain("randomgame");
    expect(snapshot.activeRepos).toHaveLength(1);
    expect(snapshot.activeRepos[0]).toMatchObject({
      name: "my-saas-app",
      branch: "feat/billing",
      remoteHost: "github.com",
    });
    expect(snapshot.recentDocs.map((d) => d.name)).toEqual(["Q4-Launch-Plan.pdf"]);
  });

  it("reports scanned context once per workspace within the throttle window", async () => {
    const sub: { listener: ((value: unknown) => void) | null } = { listener: null };
    const call = vi.fn().mockResolvedValue({ ok: true, observedAt: 1795627000 });
    const scan = vi.fn().mockResolvedValue({
      deviceName: "Alex Mac",
      platform: "macos" as const,
      installedApps: ["slack"],
      activeRepos: [],
      recentDocs: [],
    });
    let currentNow = 100_000;

    const stop = startOnboardingDiscovery({
      client: {
        subscribe: (_topic, cb) => {
          sub.listener = cb;
          return () => {
            sub.listener = null;
          };
        },
        call,
      },
      now: () => currentNow,
      scan,
    });

    sub.listener?.({ status: "ready", workspaceId: "ws_1" });
    await flush();
    expect(call).toHaveBeenCalledTimes(1);
    expect(call).toHaveBeenCalledWith(
      "onboarding.reportComputerContext",
      expect.objectContaining({
        workspace: "ws_1",
        deviceName: "Alex Mac",
        installedApps: ["slack"],
      })
    );

    // Within 30 minutes: throttled
    currentNow += 5 * 60 * 1000;
    sub.listener?.({ status: "ready", workspaceId: "ws_1" });
    await flush();
    expect(call).toHaveBeenCalledTimes(1);

    // After 30 minutes: reports again
    currentNow += 31 * 60 * 1000;
    sub.listener?.({ status: "ready", workspaceId: "ws_1" });
    await flush();
    expect(call).toHaveBeenCalledTimes(2);

    stop();
  });
});
