import type { spawn, spawnSync } from "node:child_process";

export interface ReleaseStorageAwsAdapter {
  spawnSync?: typeof spawnSync;
  spawn?: typeof spawn;
}

export function runReleaseStorageCommand(
  argv: string[],
  options?: { aws?: ReleaseStorageAwsAdapter }
): Promise<void>;

export function parseReleaseFeed(
  path: string
): { fileName: string; size: number; sha1: string; sha256: string }[];
export function parseAssetManifest(path: string): string[];
export function parsePointer(
  path: string,
  options: { required: boolean; kind?: "dmg" | "setup" }
): string | undefined;
