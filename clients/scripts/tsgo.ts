import { spawnSync } from "node:child_process";
import getExePath from "@effect/tsgo/lib/getExePath";

// The TypeScript-Go compiler with the Effect language service built in (`@effect/tsgo`), matching the installed
// `@typescript/native`. Projects that list the `@effect/language-service` plugin get its diagnostics in the check.
export function runTsgo(args: string[]): number {
  if (args[0] === "--typecheck") {
    // Keep the lower peak memory usage for local builds and other jobs.
    const parallel =
      process.env.GITHUB_JOB === "typecheck-lint-format" &&
      process.env.COMMA_TSGO_PARALLEL === "1";
    const limits = parallel ? [] : ["--builders", "1", "--checkers", "1"];
    args = ["-b", ...limits, ...args.slice(1)];
  }
  const run = spawnSync(getExePath(), args, { stdio: "inherit" });
  if (run.error) throw run.error;
  return run.status ?? 1;
}

if (import.meta.main) process.exit(runTsgo(process.argv.slice(2)));
