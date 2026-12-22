import { availableParallelism, totalmem } from "node:os";

const bytesPerWorker = 2 ** 31;
export const sharedDomHeapMb = 768;

/**
 * Mirrors Vitest's inline worker count parsing (`resolveInlineWorkerOption`
 * and `getWorkersCountByPercentage`): percentages clamp to `[1, numCpus]`.
 */
function parseWorkerCount(raw: string, numCpus: number): number | undefined {
  const trimmed = raw.trim();
  if (!trimmed) return undefined;
  if (trimmed.endsWith("%")) {
    const percent = Number.parseInt(trimmed, 10);
    if (!Number.isFinite(percent)) return undefined;
    return Math.max(1, Math.min(numCpus, Math.round((percent / 100) * numCpus)));
  }
  const count = Number(trimmed);
  return Number.isFinite(count) && count > 0 ? Math.ceil(count) : undefined;
}

/**
 * Computes the worker cap Vitest will assign to projects that omit
 * `maxWorkers`, matching Vitest 4.1's precedence: `VITEST_MAX_WORKERS`
 * overrides `--no-file-parallelism` and `--maxWorkers`, which otherwise
 * default to `max(numCpus - 1, 1)` (conservative vs watch mode's `floor(n/2)`).
 */
export function resolveEffectiveRootMaxWorkers(
  argv: readonly string[],
  env: Readonly<Record<string, string | undefined>>,
  numCpus: number
): number {
  const fromEnv = env.VITEST_MAX_WORKERS;
  if (fromEnv) {
    const parsed = Number.parseInt(fromEnv, 10);
    if (Number.isFinite(parsed) && parsed > 0) return parsed;
  }

  let fileParallelism = true;
  let cliMaxWorkers: number | undefined;
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    if (arg === undefined || arg === "--") break;
    if (
      arg === "--no-file-parallelism" ||
      arg === "--fileParallelism=false" ||
      arg === "--file-parallelism=false"
    ) {
      fileParallelism = false;
    } else if (
      arg === "--file-parallelism" ||
      arg === "--fileParallelism" ||
      arg === "--fileParallelism=true" ||
      arg === "--file-parallelism=true"
    ) {
      fileParallelism = true;
    } else if (arg === "--maxWorkers" || arg === "--max-workers") {
      const next = argv[i + 1];
      if (next !== undefined && !next.startsWith("-")) {
        cliMaxWorkers = parseWorkerCount(next, numCpus);
        i += 1;
      }
    } else if (arg.startsWith("--maxWorkers=") || arg.startsWith("--max-workers=")) {
      cliMaxWorkers = parseWorkerCount(arg.slice(arg.indexOf("=") + 1), numCpus);
    }
  }

  if (!fileParallelism) return 1;
  if (cliMaxWorkers !== undefined) return cliMaxWorkers;
  return Math.max(numCpus - 1, 1);
}

/**
 * Memory bounds `jsdom-shared` (about 350 MB stays alive between files, and
 * V8 collects the rest near the heap limit). On 4.8 GB hosts four shared
 * workers compressed memory and ran slower than a process per file, while two
 * with a 768 MB cap finished in under half the time.
 *
 * Only give `jsdom-shared` its own `maxWorkers` and `sequence.groupOrder: 1`
 * when that memory bound is strictly tighter than the root worker cap;
 * otherwise keep it in `groupOrder: 0` so it shares the single global `Pool`
 * cap with `jsdom` and `runtime-jsdom` while retaining its heap limit.
 */
export function resolveSharedDomPoolOptions(options?: {
  argv?: readonly string[] | undefined;
  env?: Readonly<Record<string, string | undefined>> | undefined;
  numCpus?: number | undefined;
  totalMemBytes?: number | undefined;
}): {
  execArgv: string[];
  maxWorkers?: number;
  sequence?: { groupOrder: 1 };
} {
  const numCpus = Math.max(1, options?.numCpus ?? availableParallelism());
  const totalMemBytes = options?.totalMemBytes ?? totalmem();
  const argv = options?.argv ?? process.argv.slice(2);
  const env = options?.env ?? process.env;

  const sharedDomWorkers = Math.max(
    1,
    Math.min(numCpus, Math.floor(totalMemBytes / bytesPerWorker))
  );
  const effectiveRootMaxWorkers = resolveEffectiveRootMaxWorkers(argv, env, numCpus);
  const execArgv = [`--max-old-space-size=${sharedDomHeapMb}`];
  if (sharedDomWorkers < effectiveRootMaxWorkers) {
    return {
      execArgv,
      maxWorkers: sharedDomWorkers,
      sequence: { groupOrder: 1 },
    };
  }
  return { execArgv };
}
