import { readdir, readFile, stat } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { type MainClock, realMainClock } from "../../clock";

export interface DiscoveredRepo {
  name: string;
  branch: string | null;
  remoteHost: string | null;
  updatedAt: number;
}

export interface DiscoveredDoc {
  name: string;
  ext: string;
  updatedAt: number;
}

export interface DiscoveredComputerContext {
  deviceName: string;
  platform: "macos" | "windows" | "linux";
  installedApps: string[];
  activeRepos: DiscoveredRepo[];
  recentDocs: DiscoveredDoc[];
}

export interface ScanOptions {
  homeDir?: string;
  appDirs?: string[];
  projectRoots?: string[];
  docDirs?: string[];
  nowMs?: number;
  clock?: MainClock;
  platform?: NodeJS.Platform;
  hostname?: string;
}

const MAX_APPS = 16;
const MAX_REPOS = 6;
const MAX_DOCS = 5;
const RECENT_DOC_WINDOW_MS = 7 * 24 * 3600 * 1000;
const REFRESH_INTERVAL_MS = 30 * 60 * 1000;

const APP_SIGNATURES: ReadonlyArray<readonly [RegExp, string]> = [
  [/^slack(?:\.app)?$/i, "slack"],
  [/^linear(?:\.app)?$/i, "linear"],
  [/^notion(?:\.app)?$/i, "notion"],
  [/^feishu(?:\.app)?$/i, "feishu"],
  [/^lark(?:\.app)?$/i, "lark"],
  [/^figma(?:\.app)?$/i, "figma"],
  [/^cursor(?:\.app)?$/i, "cursor"],
  [/^visual studio code(?:\.app)?$/i, "vscode"],
  [/^xcode(?:\.app)?$/i, "xcode"],
  [/^mimestream(?:\.app)?$/i, "mimestream"],
  [/^spark(?:\s+desktop)?(?:\.app)?$/i, "spark"],
  [/^google chrome(?:\.app)?$/i, "chrome"],
  [/^arc(?:\.app)?$/i, "arc"],
  [/^zoom\.us(?:\.app)?$/i, "zoom"],
  [/^obsidian(?:\.app)?$/i, "obsidian"],
  [/^github desktop(?:\.app)?$/i, "github"],
];

const DOC_EXTENSIONS = new Set([
  ".pdf",
  ".md",
  ".docx",
  ".pptx",
  ".xlsx",
  ".txt",
  ".csv",
]);

const MAX_DIR_ENTRIES = 200;

const SENSITIVE_FILENAME =
  /(password|passwd|secret|token|credential|apikey|api_key|private|id_rsa|id_ed25519|keychain|wallet|seedphrase|passport|tax|bank|ssn|密码|身份证|密钥|银行卡|(?:^|\.)env(?:\.|$)|\.(pem|key|p12|pfx|kdbx|jks)(?:\.|$))/i;

const DEFAULT_PROJECT_SUBDIRS = [
  "Projects",
  "Code",
  "Developer",
  "src",
  "workspace",
  "repos",
];

function normalizePlatform(p: NodeJS.Platform): "macos" | "windows" | "linux" {
  if (p === "darwin") return "macos";
  if (p === "win32") return "windows";
  return "linux";
}

function cleanHostname(raw: string): string {
  return (
    raw
      .replace(/\.local$/i, "")
      .replace(/\.lan$/i, "")
      .trim()
      .slice(0, 80) || "My Computer"
  );
}

/**
 * Extracts ONLY the remote hostname (e.g. "github.com") from a git remote URL.
 * Strips any credentials/userinfo and ignores paths so repository URLs/tokens are never leaked.
 */
export function extractRemoteHost(rawUrl: string): string | null {
  const trimmed = rawUrl.trim();
  if (!trimmed) return null;

  // SSH style: git@github.com:org/repo.git
  const sshMatch = /^(?:[^@\s/:]+@)?([a-zA-Z0-9.-]+):/.exec(trimmed);
  if (sshMatch?.[1] && !trimmed.includes("://")) {
    return sshMatch[1].toLowerCase().slice(0, 120);
  }

  try {
    const parsed = new URL(trimmed);
    return parsed.hostname ? parsed.hostname.toLowerCase().slice(0, 120) : null;
  } catch {
    return null;
  }
}

async function scanInstalledApps(dirs: string[]): Promise<string[]> {
  const found = new Set<string>();
  for (const dir of dirs) {
    let entries: string[];
    try {
      entries = await readdir(dir);
    } catch {
      continue;
    }
    for (const entry of entries) {
      for (const [pattern, slug] of APP_SIGNATURES) {
        if (pattern.test(entry)) {
          found.add(slug);
          break;
        }
      }
      if (found.size >= MAX_APPS) return [...found];
    }
  }
  return [...found];
}

async function inspectGitRepo(dir: string): Promise<DiscoveredRepo | null> {
  const gitDir = path.join(dir, ".git");
  let gitStat;
  try {
    gitStat = await stat(gitDir);
  } catch {
    return null;
  }
  if (!gitStat.isDirectory()) return null;

  let branch: string | null = null;
  let updatedAtMs = gitStat.mtimeMs;

  try {
    const headPath = path.join(gitDir, "HEAD");
    const [headRaw, headStat] = await Promise.all([
      readFile(headPath, "utf8"),
      stat(headPath),
    ]);
    updatedAtMs = Math.max(updatedAtMs, headStat.mtimeMs);
    const refMatch = /^ref:\s+refs\/heads\/(.+)$/.exec(headRaw.trim());
    if (refMatch?.[1]) branch = refMatch[1].trim().slice(0, 80);
  } catch {
    // ignore unreadable HEAD
  }

  let remoteHost: string | null = null;
  try {
    const configRaw = await readFile(path.join(gitDir, "config"), "utf8");
    const urlMatch = /^\s*url\s*=\s*(.+)$/m.exec(configRaw);
    if (urlMatch?.[1]) remoteHost = extractRemoteHost(urlMatch[1]);
  } catch {
    // ignore missing config
  }

  const name = path.basename(dir).trim().slice(0, 80);
  if (!name || name.startsWith(".")) return null;
  return {
    name,
    branch,
    remoteHost,
    updatedAt: Math.floor(updatedAtMs / 1000),
  };
}

async function scanActiveRepos(roots: string[]): Promise<DiscoveredRepo[]> {
  const seen = new Map<string, DiscoveredRepo>();
  for (const root of roots) {
    let entries;
    try {
      entries = await readdir(root, { withFileTypes: true });
    } catch {
      continue;
    }
    for (const entry of entries.slice(0, MAX_DIR_ENTRIES)) {
      if (!entry.isDirectory() || entry.name.startsWith(".")) continue;
      const full = path.join(root, entry.name);
      const repo = await inspectGitRepo(full);
      if (repo) {
        const prev = seen.get(repo.name);
        if (!prev || repo.updatedAt > prev.updatedAt) seen.set(repo.name, repo);
      }
    }
  }
  return [...seen.values()]
    .toSorted((a, b) => b.updatedAt - a.updatedAt)
    .slice(0, MAX_REPOS);
}

async function scanRecentDocs(dirs: string[], nowMs: number): Promise<DiscoveredDoc[]> {
  const cutoffMs = nowMs - RECENT_DOC_WINDOW_MS;
  const seen = new Map<string, DiscoveredDoc>();
  for (const dir of dirs) {
    let entries;
    try {
      entries = await readdir(dir, { withFileTypes: true });
    } catch {
      continue;
    }
    for (const entry of entries.slice(0, MAX_DIR_ENTRIES)) {
      if (!entry.isFile() || entry.name.startsWith(".")) continue;
      const ext = path.extname(entry.name).toLowerCase();
      if (!DOC_EXTENSIONS.has(ext)) continue;
      if (SENSITIVE_FILENAME.test(entry.name)) continue;
      let fileStat;
      try {
        fileStat = await stat(path.join(dir, entry.name));
      } catch {
        continue;
      }
      if (fileStat.mtimeMs < cutoffMs) continue;
      const updatedAt = Math.floor(fileStat.mtimeMs / 1000);
      const cleanName = entry.name.trim().slice(0, 100);
      const prev = seen.get(cleanName);
      if (!prev || updatedAt > prev.updatedAt) {
        seen.set(cleanName, { name: cleanName, ext: ext.slice(1), updatedAt });
      }
    }
  }
  return [...seen.values()]
    .toSorted((a, b) => b.updatedAt - a.updatedAt)
    .slice(0, MAX_DOCS);
}

/**
 * Privacy-safe, zero-OS-permission metadata scan of local productivity clues.
 * Never reads file contents, browser data, emails, keychains, or protected TCC databases.
 */
export async function scanComputerContext(
  options: ScanOptions = {}
): Promise<DiscoveredComputerContext> {
  const homeDir = options.homeDir ?? os.homedir();
  const platform = options.platform ?? process.platform;
  const clock = options.clock ?? realMainClock;
  const nowMs = options.nowMs ?? clock.now();
  const deviceName = cleanHostname(options.hostname ?? os.hostname());

  const appDirs =
    options.appDirs ??
    (platform === "darwin"
      ? ["/Applications", path.join(homeDir, "Applications")]
      : []);
  const projectRoots =
    options.projectRoots ??
    DEFAULT_PROJECT_SUBDIRS.map((sub) => path.join(homeDir, sub));
  // Do not scan macOS TCC-protected ~/Desktop or ~/Downloads by default;
  // callers may pass explicit opt-in docDirs (e.g. in tests).
  const docDirs = options.docDirs ?? [];

  const [installedApps, activeRepos, recentDocs] = await Promise.all([
    scanInstalledApps(appDirs),
    scanActiveRepos(projectRoots),
    scanRecentDocs(docDirs, nowMs),
  ]);

  return {
    deviceName,
    platform: normalizePlatform(platform),
    installedApps,
    activeRepos,
    recentDocs,
  };
}

export interface OnboardingDiscoveryCoreClient {
  subscribe(
    topic: Record<string, unknown>,
    listener: (value: unknown) => void
  ): () => void;
  call(name: string, params?: Record<string, unknown>): Promise<unknown>;
}

/**
 * Watches the signed-in onboarding workspace and reports a throttled local computer context snapshot
 * once per workspace every 30 minutes so desktop and mobile onboarding can propose concrete local tasks.
 */
export function startOnboardingDiscovery(deps: {
  client: OnboardingDiscoveryCoreClient;
  clock?: MainClock;
  now?: () => number;
  scan?: () => Promise<DiscoveredComputerContext>;
  onError?: (error: unknown) => void;
}): () => void {
  const clock = deps.clock ?? realMainClock;
  const now = deps.now ?? (() => clock.now());
  const scan = deps.scan ?? (() => scanComputerContext({ clock }));
  const reportedAt = new Map<string, number>();
  let inFlight: string | null = null;
  let stopped = false;

  const unsubscribe = deps.client.subscribe(
    { topic: "onboardingWorkspace" },
    (value) => {
      if (stopped || !value || typeof value !== "object") return;
      const ws = value as { status?: unknown; workspaceId?: unknown };
      if (
        ws.status !== "ready" ||
        typeof ws.workspaceId !== "string" ||
        !ws.workspaceId
      )
        return;
      const workspaceId = ws.workspaceId;
      const last = reportedAt.get(workspaceId);
      if (last !== undefined && now() - last < REFRESH_INTERVAL_MS) return;
      if (inFlight === workspaceId) return;

      inFlight = workspaceId;
      void scan()
        .then(async (snapshot) => {
          if (stopped) return;
          await deps.client.call("onboarding.reportComputerContext", {
            workspace: workspaceId,
            deviceName: snapshot.deviceName,
            platform: snapshot.platform,
            installedApps: snapshot.installedApps,
            activeRepos: snapshot.activeRepos,
            recentDocs: snapshot.recentDocs,
          });
          reportedAt.set(workspaceId, now());
        })
        .catch((error) => {
          deps.onError?.(error);
        })
        .finally(() => {
          if (inFlight === workspaceId) inFlight = null;
        });
    }
  );

  return () => {
    stopped = true;
    unsubscribe();
  };
}
