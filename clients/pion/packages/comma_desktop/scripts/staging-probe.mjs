// `comma_desktop --probe` for CI, with one more try when staging or the way to it hiccuped.
//
//   node staging-probe.mjs <seconds> <comma_desktop> --probe <url>
//
// Staging answers 502 for a moment while it is deployed, which says nothing about the build under test. Only a 5xx, or
// a connection that was not made or was dropped, gets the second try: a TLS or certificate failure, another status, a
// crash or an unknown error fails at once, and what fails twice fails. Both answers are printed. Exits as the last
// run did, or 124 when <seconds> ran out.
import { spawnSync } from "node:child_process";
import { pathToFileURL } from "node:url";

const PAUSE_MS = 2000;
// (comma_tls's and comma_net's own words; what a TLS stack says is not among them)
const NETWORK = [/^cannot resolve /, /^cannot connect to /, /^the connection closed before the response ended$/];

/** Why the probe's answer may be a passing hiccup, or null. The probe is decided by its first exchange. */
export function transient(stdout) {
  let first;
  try {
    first = JSON.parse(stdout).exchanges[0];
  } catch {
    return null;
  }
  if (first?.status >= 500 && first.status <= 599) return `HTTP ${first.status}`;
  if (typeof first?.error === "string" && NETWORK.some((words) => words.test(first.error))) return first.error;
  return null;
}

/** `run(ms)` is one probe of at most `ms`: { code, stdout }, code null when it was stopped for time. */
export function probe({ run, limitMs, now = Date.now, pause = sleep, log = console.log }) {
  const end = now() + limitMs;
  const once = () => {
    const { code, stdout } = run(Math.max(1, end - now()));
    log(stdout.trimEnd());
    return { code: code ?? 124, why: code === null || code === 0 ? null : transient(stdout) };
  };
  const first = once();
  if (!first.why || end - now() <= PAUSE_MS) return first.code;
  log(`::warning title=Staging probe::${first.why}; trying once more`);
  pause(PAUSE_MS);
  return once().code;
}

function sleep(ms) {
  Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms);
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const [seconds, command, ...args] = process.argv.slice(2);
  if (!(Number(seconds) > 0) || !command) {
    console.error("usage: staging-probe.mjs <seconds> <command> [<arg>...]");
    process.exit(2);
  }
  process.exit(probe({
    limitMs: Number(seconds) * 1000,
    run(ms) {
      const done = spawnSync(command, args, { encoding: "utf8", stdio: ["ignore", "pipe", "inherit"], timeout: ms, killSignal: "SIGKILL" });
      if (done.error && done.error.code !== "ETIMEDOUT") throw done.error;
      // (ended by a signal that was not the clock's: a crash)
      return { code: done.error ? null : done.status ?? 1, stdout: done.stdout ?? "" };
    },
  }));
}
