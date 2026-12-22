#!/usr/bin/env node
import { readFile } from "node:fs/promises";
import { resolve } from "node:path";
import {
  clientCiOutputs,
  gitChangedFiles,
  validateClientGate,
  writeGitHubOutput,
} from "./client-ci-lib.mjs";

const repositoryRoot = resolve(import.meta.dirname, "../..");
const [command, ...args] = process.argv.slice(2);

if (command === "changes") {
  const options = parseOptions(args);
  const base = options.get("base");
  const head = options.get("head");
  const list = options.get("files");
  const output = process.env.GITHUB_OUTPUT;
  if (!((base && head) || list) || !output) {
    finish(["changes requires --base and --head, or --files, and GITHUB_OUTPUT."]);
  }
  // `--files` names a file listing the changed paths, one per line; `--all
  // true` says the list is incomplete (an API page limit), so all of it runs.
  const all = options.get("all") === "true";
  const files = list
    ? (await readFile(list, "utf8")).split(/\r?\n/).filter(Boolean)
    : gitChangedFiles(base, head, repositoryRoot);
  // `--android-files` lists the paths since the last staging release on main,
  // so a run replaced by a newer push still publishes its Android changes.
  const androidList = options.get("android-files");
  const androidFiles = androidList
    ? (await readFile(androidList, "utf8")).split(/\r?\n/).filter(Boolean)
    : files;
  const outputs = clientCiOutputs(files, {
    all,
    scope: options.get("scope"),
    pullRequest: options.get("event") === "pull_request",
    androidFiles,
    androidAll: options.get("android-all") === "true",
  });
  for (const [key, value] of Object.entries(outputs)) {
    await writeGitHubOutput(output, key, String(value));
  }
  console.log(
    `Client CI ${outputs.client ? "required" : "not required"} for ${files.length} changed file(s).`
  );
} else if (command === "gate") {
  let needs;
  try {
    needs = JSON.parse(process.env.CLIENT_CI_NEEDS ?? "");
  } catch {
    finish(["CLIENT_CI_NEEDS must contain the GitHub Actions needs JSON."]);
  }
  const isMainPush =
    process.env.GITHUB_EVENT_NAME === "push" &&
    process.env.GITHUB_REF === "refs/heads/main";
  const reusedJobs = isMainPush
    ? (process.env.CLIENT_CI_REUSED_JOBS ?? "")
        .split(",")
        .map((name) => name.trim())
        .filter(Boolean)
    : [];
  finish(
    validateClientGate(needs, {
      fullE2e: process.env.CLIENT_CI_FULL_E2E !== "false",
      reusedJobs,
      reuseJob: process.env.CLIENT_CI_REUSE_JOB || undefined,
    }),
    "Required Client CI passed."
  );
} else {
  finish(["Usage: client-ci.mjs <changes|gate>."]);
}

function parseOptions(values) {
  const options = new Map();
  for (let index = 0; index < values.length; index += 2) {
    const key = values[index]?.replace(/^--/, "");
    const value = values[index + 1];
    if (key && value) options.set(key, value);
  }
  return options;
}

function finish(failures, successMessage) {
  if (failures.length > 0) {
    console.error("Client CI failed:");
    for (const failure of failures) console.error(`- ${failure}`);
    process.exit(1);
  }
  if (successMessage) console.log(successMessage);
}
