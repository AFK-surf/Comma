import { availableParallelism } from "node:os";

/**
 * How many native parts build at once: `COMMA_NATIVE_BUILD_JOBS` (a positive
 * integer, at most the CPU count), else 2 to 4 by CPU count. Each Swift or
 * Xcode build is itself parallel, so more lanes than this only contend.
 */
export function nativeBuildJobs(
  requested = process.env.COMMA_NATIVE_BUILD_JOBS,
  cpus = availableParallelism()
) {
  const value = requested?.trim();
  if (value && /^[1-9]\d*$/.test(value)) return Math.min(Number(value), cpus);
  return Math.min(4, Math.max(2, cpus));
}

/** Collects a task's output, which the pool prints whole when the task ends. */
export type NativeBuildOutput = { write(chunk: string | Uint8Array): void };

export type NativeBuildTask = {
  name: string;
  /** The task's usual time: the longest start first (LPT). */
  expectedSeconds: number;
  run(output: NativeBuildOutput): Promise<void> | void;
};

export type NativeBuildReport = {
  name: string;
  seconds: number;
  output: Buffer;
  error?: unknown;
};

/** A finished task's report as printed: its status, its whole output, and why it failed. */
export function formatNativeBuildReport({
  name,
  seconds,
  output,
  error,
}: NativeBuildReport) {
  const status = error === undefined ? "built" : "FAILED";
  const lines = [`[build-native] ${name} ${status} in ${seconds.toFixed(1)}s\n`];
  const text = output.toString();
  if (text) lines.push(text.endsWith("\n") ? text : `${text}\n`);
  if (error !== undefined) {
    const reason =
      error instanceof Error ? (error.stack ?? error.message) : String(error);
    lines.push(`${reason}\n`);
  }
  return lines.join("");
}

function printReport(report: NativeBuildReport) {
  process.stdout.write(formatNativeBuildReport(report));
}

/**
 * Runs independent tasks, at most `jobs` at once, the longest first. After a
 * failure it starts no more tasks, waits for the running ones to end (no build
 * keeps writing after the script exits), and then throws the first error.
 */
export async function runNativeBuildPool(
  tasks: NativeBuildTask[],
  {
    jobs,
    report = printReport,
    now = () => performance.now(),
  }: {
    jobs: number;
    report?: (report: NativeBuildReport) => void;
    now?: () => number;
  }
) {
  // A stable sort: equal expected times keep their given order.
  const queue = tasks.toSorted((a, b) => b.expectedSeconds - a.expectedSeconds);
  const finished: { name: string; seconds: number }[] = [];
  let failure: { error: unknown } | undefined;

  async function lane() {
    while (!failure && queue.length > 0) {
      const task = queue.shift()!;
      const chunks: Buffer[] = [];
      const started = now();
      let error: unknown;
      try {
        await task.run({ write: (chunk) => chunks.push(Buffer.from(chunk)) });
      } catch (caught) {
        error = caught ?? new Error(`${task.name} failed`);
        failure ??= { error };
      }
      const seconds = (now() - started) / 1000;
      finished.push({ name: task.name, seconds });
      report({ name: task.name, seconds, output: Buffer.concat(chunks), error });
    }
  }

  const lanes = Math.max(1, Math.min(jobs, queue.length));
  await Promise.all(Array.from({ length: lanes }, lane));
  if (failure) throw failure.error;
  return finished;
}
