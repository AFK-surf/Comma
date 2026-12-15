import { describe, expect, it } from "vitest";
import {
  type NativeBuildReport,
  type NativeBuildTask,
  formatNativeBuildReport,
  nativeBuildJobs,
  runNativeBuildPool,
} from "../scripts/native-build-pool";

/** Tasks that end only when the test ends them. */
function controlledTasks(expected: Record<string, number>) {
  const started: string[] = [];
  const running = new Set<string>();
  let mostRunning = 0;
  const finish = new Map<string, (error?: Error) => void>();
  const tasks: NativeBuildTask[] = Object.entries(expected).map(
    ([name, expectedSeconds]) => ({
      name,
      expectedSeconds,
      run: (output) =>
        new Promise<void>((resolve, reject) => {
          started.push(name);
          running.add(name);
          mostRunning = Math.max(mostRunning, running.size);
          output.write(`${name} log\n`);
          finish.set(name, (error) => {
            running.delete(name);
            if (error) reject(error);
            else resolve();
          });
        }),
    })
  );
  return {
    tasks,
    started,
    running,
    mostRunning: () => mostRunning,
    finish: (name: string, error?: Error) => finish.get(name)!(error),
  };
}

async function settle() {
  for (let turn = 0; turn < 10; turn += 1) await Promise.resolve();
}

describe("native build pool", () => {
  it("runs at most the given number of tasks at once, longest expected first", async () => {
    const build = controlledTasks({ fast: 1, slowest: 35, slow: 30, middle: 20 });
    const reports: NativeBuildReport[] = [];
    const pool = runNativeBuildPool(build.tasks, {
      jobs: 2,
      report: (report) => reports.push(report),
    });
    await settle();
    expect(build.started).toEqual(["slowest", "slow"]);

    build.finish("slow");
    await settle();
    expect(build.started).toEqual(["slowest", "slow", "middle"]);
    build.finish("slowest");
    await settle();
    build.finish("middle");
    await settle();
    build.finish("fast");

    const finished = await pool;
    expect(build.mostRunning()).toBe(2);
    expect(finished.map(({ name }) => name)).toEqual([
      "slow",
      "slowest",
      "middle",
      "fast",
    ]);
    // Each task's output is reported whole, after it ends.
    expect(reports.map(({ name, output }) => [name, output.toString()])).toEqual([
      ["slow", "slow log\n"],
      ["slowest", "slowest log\n"],
      ["middle", "middle log\n"],
      ["fast", "fast log\n"],
    ]);
  });

  it("starts nothing after a failure and throws only when running tasks end", async () => {
    const build = controlledTasks({ broken: 30, running: 20, queued: 10 });
    const reports: NativeBuildReport[] = [];
    let settled = false;
    const pool = runNativeBuildPool(build.tasks, {
      jobs: 2,
      report: (report) => reports.push(report),
    });
    void pool.catch(() => undefined).finally(() => (settled = true));
    await settle();

    const failure = new Error("swift build exited with 1");
    build.finish("broken", failure);
    await settle();
    expect(settled).toBe(false);
    expect(build.running).toEqual(new Set(["running"]));

    build.finish("running");
    await expect(pool).rejects.toBe(failure);
    expect(build.started).toEqual(["broken", "running"]);
    expect(reports.map(({ name, error }) => [name, error])).toEqual([
      ["broken", failure],
      ["running", undefined],
    ]);
  });

  it("reports why each of two failed tasks failed and throws the first", async () => {
    const build = controlledTasks({ first: 30, second: 20, queued: 10 });
    const reports: NativeBuildReport[] = [];
    const pool = runNativeBuildPool(build.tasks, {
      jobs: 2,
      report: (report) => reports.push(report),
    });
    void pool.catch(() => undefined);
    await settle();

    const first = new Error("swift build exited with 1");
    const second = new Error("xcodebuild exited with 65");
    build.finish("first", first);
    await settle();
    build.finish("second", second);
    await expect(pool).rejects.toBe(first);
    expect(build.started).toEqual(["first", "second"]);

    const printed = reports.map(formatNativeBuildReport);
    expect(printed[0]).toMatch(/^\[build-native\] first FAILED in /);
    expect(printed[0]).toContain("first log\nError: swift build exited with 1\n");
    expect(printed[1]).toMatch(/^\[build-native\] second FAILED in /);
    expect(printed[1]).toContain("second log\nError: xcodebuild exited with 65\n");
  });
});

describe("native build jobs", () => {
  it("defaults to two to four by CPU count", () => {
    expect([1, 3, 4, 16].map((cpus) => nativeBuildJobs(undefined, cpus))).toEqual([
      2, 3, 4, 4,
    ]);
  });

  it("takes COMMA_NATIVE_BUILD_JOBS up to the CPU count and ignores other values", () => {
    expect(nativeBuildJobs("1", 4)).toBe(1);
    expect(nativeBuildJobs(" 3 ", 4)).toBe(3);
    expect(nativeBuildJobs("12", 4)).toBe(4);
    for (const value of ["", "0", "-2", "1.5", "2x", "abc"]) {
      expect(nativeBuildJobs(value, 8)).toBe(4);
    }
  });
});
