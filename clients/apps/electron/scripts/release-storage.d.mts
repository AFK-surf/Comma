import type { spawn, spawnSync } from "node:child_process";

export interface ReleaseStorageAwsAdapter {
  spawnSync?: typeof spawnSync;
  spawn?: typeof spawn;
}

export function runReleaseStorageCommand(
  argv: string[],
  options?: { aws?: ReleaseStorageAwsAdapter }
): Promise<void>;
