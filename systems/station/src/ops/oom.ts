// Lightweight read-only Linux OOM and memory inspection (/proc/vmstat, /proc/meminfo).
// Zero background polling: callers snapshot `oom_kill` at process/turn start and diff on non-zero exit.
import { readFileSync } from "node:fs";
import { platform } from "../platform/index.ts";

export type MemInfo = {
  memTotalMiB: number;
  swapTotalMiB: number;
};

export type OomReader = {
  readOomKillCount: () => number | null;
  readMemInfo: () => MemInfo | null;
};

const DEFAULT_VMSTAT = "/proc/vmstat";
const DEFAULT_MEMINFO = "/proc/meminfo";

export function parseOomKillCount(content: string): number | null {
  const match = /^oom_kill\s+(\d+)\s*$/m.exec(content);
  if (!match) return null;
  const value = Number(match[1]);
  return Number.isSafeInteger(value) && value >= 0 ? value : null;
}

export function readOomKillCount(vmstatPath = DEFAULT_VMSTAT): number | null {
  if (vmstatPath === DEFAULT_VMSTAT && platform.os !== "linux") return null;
  try {
    return parseOomKillCount(readFileSync(vmstatPath, "utf8"));
  } catch {
    return null;
  }
}

export function parseMemInfo(content: string): MemInfo | null {
  const memMatch = /^MemTotal:\s+(\d+)\s+kB\s*$/m.exec(content);
  if (!memMatch) return null;
  const memKiB = Number(memMatch[1]);
  if (!Number.isFinite(memKiB) || memKiB <= 0) return null;
  const swapMatch = /^SwapTotal:\s+(\d+)\s+kB\s*$/m.exec(content);
  const swapKiB = swapMatch ? Number(swapMatch[1]) : 0;
  return {
    memTotalMiB: Math.round(memKiB / 1024),
    swapTotalMiB: Number.isFinite(swapKiB) && swapKiB > 0 ? Math.round(swapKiB / 1024) : 0,
  };
}

export function readMemInfo(meminfoPath = DEFAULT_MEMINFO): MemInfo | null {
  if (meminfoPath === DEFAULT_MEMINFO && platform.os !== "linux") return null;
  try {
    return parseMemInfo(readFileSync(meminfoPath, "utf8"));
  } catch {
    return null;
  }
}

export function oomKillDelta(before: number | null, after: number | null): number {
  if (before === null || after === null) return 0;
  return Math.max(0, after - before);
}

export function formatMemSize(mib: number): string {
  if (mib >= 1024) {
    return mib % 1024 === 0 ? `${mib / 1024} GiB` : `${(mib / 1024).toFixed(1)} GiB`;
  }
  return `${mib} MiB`;
}

export function formatMemSummary(info: MemInfo | null): string {
  if (!info) return "";
  return `RAM ${formatMemSize(info.memTotalMiB)}, swap ${formatMemSize(info.swapTotalMiB)}`;
}

export function isOomExitCodeOrSignal(said: string): boolean {
  return said === "SIGKILL" || said === "137" || said === "signal KILL";
}

export function isOomExitMessage(message: string): boolean {
  return /^[a-z0-9_-]+(?: app-server)? exited \((?:SIGKILL|signal KILL|137)(?:\)| - likely killed by the sandbox Linux OOM killer\b)/.test(
    message,
  );
}

export function isProcessOomAttributedMessage(message: string): boolean {
  return /^[a-z0-9_-]+(?: app-server)? exited \((?:SIGKILL|signal KILL|137) - likely killed by the sandbox Linux OOM killer\b/.test(
    message,
  );
}

let activeReader: OomReader = {
  readOomKillCount: () => readOomKillCount(),
  readMemInfo: () => readMemInfo(),
};

export function getOomReader(): OomReader {
  return activeReader;
}

/// Test-only hook to inject deterministic /proc readings on non-Linux hosts.
export function setOomReaderForTest(reader: OomReader | null): void {
  activeReader = reader ?? {
    readOomKillCount: () => readOomKillCount(),
    readMemInfo: () => readMemInfo(),
  };
}
