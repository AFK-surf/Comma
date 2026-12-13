import { execFile } from "node:child_process";
import { promisify } from "node:util";

const run = promisify(execFile);

const BUNDLE_ID_RE = /^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$/;

/** OS-owned bundle icon; looked up once each in a bounded cache. */
export function createMeetingAppIconReader(helperPath: string | undefined) {
  const cache = new Map<string, Promise<string | undefined>>();
  return (bundleIdentifier: string): Promise<string | undefined> => {
    if (!helperPath || !BUNDLE_ID_RE.test(bundleIdentifier))
      return Promise.resolve(undefined);
    const cached = cache.get(bundleIdentifier);
    if (cached) return cached;
    if (cache.size >= 128) cache.delete(cache.keys().next().value!);
    const icon = run(helperPath, ["--app-icon", bundleIdentifier], {
      encoding: "buffer",
      maxBuffer: 64 * 1024,
      timeout: 2_000,
      killSignal: "SIGKILL",
    })
      .then(({ stdout }) =>
        stdout.length ? `data:image/png;base64,${stdout.toString("base64")}` : undefined
      )
      .catch(() => undefined);
    cache.set(bundleIdentifier, icon);
    return icon;
  };
}
