import { execFileSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, relative, resolve } from "node:path";

const [platform, ...shardFiles] = process.argv.slice(2);
const macOS = platform === "macos";
if (!(macOS && !shardFiles.length) && !(platform === "linux" && shardFiles.length)) {
  throw new Error(
    "Usage: node scripts/browser-platform.mjs macos | linux <shard files...>"
  );
}

const macTag = "macos-host";
const temp = mkdtempSync(join(tmpdir(), "comma-browser-platform-"));
const readReport = (path) => JSON.parse(readFileSync(path, "utf8"));
const runVitest = (command, args) =>
  execFileSync("pnpm", ["exec", "vitest", command, "--project", "browser", ...args], {
    env: { ...process.env, NODE_ENV: "test" },
    stdio: "inherit",
  });

try {
  const list = join(temp, "list.json");
  runVitest("list", [
    "--static-parse",
    `--tags-filter=${macTag}*`,
    `--json=${list}`,
    ...shardFiles,
  ]);
  const macFiles = new Set(readReport(list).map(({ file }) => resolve(file)));
  if (macOS && !macFiles.size) throw new Error("No macOS host test files found");

  const report = join(temp, "run.json");
  runVitest("run", [
    "--maxWorkers=1",
    macOS ? `--tags-filter=${macTag}*` : `--tags-filter=not ${macTag}-only`,
    "--reporter=default",
    "--reporter=json",
    `--outputFile=${report}`,
    ...(macOS ? [...macFiles].toSorted() : shardFiles),
  ]);

  const results = readReport(report);
  if (macOS) {
    if (!(results.numPassedTests > 0)) throw new Error("No macOS host tests passed");
  } else {
    // Linux collects the tags even on skipped tests. Check each shard to
    // catch Mac tags that static discovery could not see.
    const missing = results.testResults
      .filter(
        (file) =>
          !macFiles.has(resolve(file.name)) &&
          file.assertionResults.some((test) =>
            test.tags?.some((tag) => tag.startsWith(macTag))
          )
      )
      .map((file) => relative(process.cwd(), file.name))
      .toSorted();
    if (missing.length) {
      throw new Error(
        `Mac host tests missing from static discovery. Use literal test tags or a module tag in:\n${missing.join("\n")}`
      );
    }
  }
} finally {
  rmSync(temp, { recursive: true, force: true });
}
