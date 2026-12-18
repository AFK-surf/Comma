// Runs the station's test files, the slowest first.
//
//   node test/support/run-tests.ts [--import <module>]… [--test-timeout=<ms>] [--test-concurrency=<n>] <file>…
//
// `node --test` starts its files in name order, so a slow file late in that order runs alone at the end of the suite
// (test/connector/archive.test.ts, about a minute, started past the 90th of 123 files). run() from node:test starts
// them in the order given: RUN_FIRST, the slowest files, then the rest by name. Each --import goes to every test
// file's process, as `node --import … --test` would; a file's process has NODE_TEST_CONTEXT, so watchdog.mjs runs.
// The run fails when a test fails, the runner reports an error, or no test passed.
import { relative, resolve } from "node:path";
import { run } from "node:test";
import { spec } from "node:test/reporters";

/// The slowest files, slowest first (seconds alone on the CI mac mini, under the whole suite's load).
export const RUN_FIRST = [
  "test/connector/archive.test.ts", // 59
  "test/mini-apps.test.ts", // 28
  "test/coding.test.ts", // 27
  "test/coding-diff.test.ts", // 21
  "test/agy.test.ts", // 11
  "test/connector/durable-archive.test.ts",
];

/// `files` once each (`./a` and `a` are one file), those in `first` in its order, then the rest by name. Only files
/// given: a file of `first` not in `files` is not added.
export function orderTestFiles(files: readonly string[], first: readonly string[] = RUN_FIRST): string[] {
  const key = (file: string) => relative(process.cwd(), resolve(file));
  const given = new Map<string, string>();
  for (const file of files) if (!given.has(key(file))) given.set(key(file), file);
  const head = [...new Set(first.map(key))].filter((k) => given.has(k));
  const rest = [...given.keys()].filter((k) => !head.includes(k)).sort();
  return [...head, ...rest].map((k) => given.get(k) as string);
}

function main(argv: string[]) {
  const execArgv: string[] = [];
  const files: string[] = [];
  let timeout: number | undefined;
  let concurrency: number | true = true;
  const value = (arg: string, name: string, i: number): [string, number] => {
    if (arg.startsWith(`${name}=`)) return [arg.slice(name.length + 1), i];
    if (i + 1 >= argv.length) throw new Error(`${name} needs a value`);
    return [argv[i + 1], i + 1];
  };
  const count = (text: string, name: string) => {
    const n = Number(text);
    if (!Number.isInteger(n) || n < 1) throw new Error(`${name}: not a positive integer: ${text}`);
    return n;
  };
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    const name = arg.split("=")[0];
    if (name === "--import") {
      const [module, next] = value(arg, name, i);
      execArgv.push(`--import=${module}`);
      i = next;
    } else if (name === "--test-timeout") {
      const [ms, next] = value(arg, name, i);
      timeout = count(ms, name);
      i = next;
    } else if (name === "--test-concurrency") {
      const [n, next] = value(arg, name, i);
      concurrency = count(n, name);
      i = next;
    } else if (arg.startsWith("-")) {
      throw new Error(`unknown option ${arg}`);
    } else {
      files.push(arg);
    }
  }
  if (files.length === 0) throw new Error("usage: run-tests.ts [--import <module>]… [--test-timeout=<ms>] [--test-concurrency=<n>] <file>…");

  let passed = 0;
  const fail = () => {
    process.exitCode = 1;
  };
  const stream = run({ files: orderTestFiles(files), concurrency, isolation: "process", timeout, execArgv });
  stream.on("test:pass", (event) => {
    if (!event.skip && !event.todo) passed++;
  });
  stream.on("test:fail", fail);
  stream.on("error", (error) => {
    console.error(`[run-tests] ${error instanceof Error ? error.stack : String(error)}`);
    fail();
  });
  stream.compose(new spec()).pipe(process.stdout);
  process.once("beforeExit", () => {
    if (passed > 0) return;
    console.error("[run-tests] no test passed");
    fail();
  });
}

if (import.meta.main) {
  try {
    main(process.argv.slice(2));
  } catch (error) {
    console.error(`[run-tests] ${error instanceof Error ? error.message : String(error)}`);
    process.exitCode = 1;
  }
}
