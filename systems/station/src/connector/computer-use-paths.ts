// Where Computer Use's helper app and daemon socket live. The socket is per runtime (namespace or root), under the
// temp directory, and always fits macOS's 104-byte Unix socket path.
import { createHash } from "node:crypto";
import { realpathSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, normalize, resolve } from "node:path";
import { platform } from "../platform/index.ts";

export const COMPUTER_USE_HELLO_MESSAGE = "comma-computer-use-daemon";
export const COMPUTER_USE_SOCKET_DIRECTORY_NAME = "comma-computer-use";
export const COMPUTER_USE_SOCKET_FILE_NAME = "computeruse.sock";
export const COMPUTER_USE_SOCKET_PATH_MAX_BYTES = 104;
export const WINDOWS_LIVE_CONTROL_DRIVER_NAME = "comma-qcc-driver.exe";
export const WINDOWS_LIVE_CONTROL_PIPE_PREFIX = "\\\\.\\pipe\\comma-qcc-";
const WINDOWS_PIPE_NAME_PATTERN = /^\\\\\.\\pipe\\[a-zA-Z0-9._-]+$/;
const WINDOWS_PIPE_PATH_MAX_CHARS = 250;
const SOCKET_HASH_LENGTH = 16;
const SOCKET_LABEL_LENGTH = 12;

/** Desktop builds name the helper for their release flavor. */
export const COMPUTER_USE_HELPER_APP_NAME = process.env.COMMA_COMPUTER_USE_HELPER_APP_NAME ?? "Comma Computer Use.app";

/** The helper ships beside the station executable, under native/macos (Cua Driver under native/windows). */
export function defaultComputerUseHelperAppPath(executable = process.execPath): string {
  if (platform.hasWindowsComputerUse) return join(dirname(executable), "native", "windows", "cua-driver.exe");
  if (!platform.hasComputerUse) return "";
  return join(dirname(executable), "native", "macos", COMPUTER_USE_HELPER_APP_NAME);
}

/** Local Windows Named Pipe path check: accepts only `\\.\pipe\<safe-name>`, rejecting remote UNC hosts and traversal. */
export function isWindowsNamedPipePath(value: string): boolean {
  const trimmed = value.trim();
  return trimmed.length > 0 && trimmed.length <= WINDOWS_PIPE_PATH_MAX_CHARS && WINDOWS_PIPE_NAME_PATTERN.test(trimmed);
}

/** Dedicated Windows QCC daemon binary path (separate from Cua Driver's `cua-driver.exe`). */
export function defaultWindowsLiveControlDriverPath(
  executable = process.execPath,
  env: Record<string, string | undefined> = process.env,
  enabled = platform.liveControlTransport === "named_pipe",
): string {
  if (!enabled) return "";
  const explicit = (env.COMMA_QCC_DRIVER ?? "").trim();
  if (explicit) return explicit;
  return join(dirname(executable), "native", "windows", WINDOWS_LIVE_CONTROL_DRIVER_NAME);
}

/**
 * Per-user and per-runtime Windows QCC Named Pipe path, strictly separate from Cua Driver and macOS sockets.
 * The `<user_hash>` input uses explicit `userSid` / `COMMA_QCC_USER_SID` when configured, and otherwise falls back
 * to hashing `USERDOMAIN`, `USERNAME`, and `USERPROFILE` from `env` (no Win32 SID lookup happens in this pure path
 * helper). Hashing is strictly for collision isolation; access control is enforced by the daemon's current-user token
 * SID DACL (`D:P(A;;GA;;;<sid>)`), `PIPE_REJECT_REMOTE_CLIENTS`, `FILE_FLAG_FIRST_PIPE_INSTANCE`, and `auth_token`.
 */
export function windowsLiveControlPipePathForRuntime(
  runtimeNamespace: string,
  runtimeRoot: string,
  userSid = "",
  env: Record<string, string | undefined> = process.env,
): string {
  const sid = (userSid || env.COMMA_QCC_USER_SID || "").trim();
  const userKey = sid
    ? `sid:${sid}`
    : `user:${(env.USERDOMAIN ?? "").trim()}\\${(env.USERNAME ?? "").trim()}|${(env.USERPROFILE ?? "").trim()}`;
  const userHash = createHash("sha256").update(userKey).digest("hex").slice(0, 12);
  const rawIdentity = computerUseSocketIdentity(runtimeNamespace, runtimeRoot) || "default";
  const safeIdentity = rawIdentity.replace(/[^a-zA-Z0-9._-]/gu, "_");
  return `${WINDOWS_LIVE_CONTROL_PIPE_PREFIX}${userHash}-${safeIdentity}`;
}

export function defaultComputerUseSocketPath(): string {
  return computerUseSocketPathForRuntime("", "");
}

export function computerUseSocketPathForRuntime(runtimeNamespace: string, runtimeRoot: string, tempRoot = normalize(tmpdir())): string {
  if (!platform.hasComputerUse) return "";
  const identity = computerUseSocketIdentity(runtimeNamespace, runtimeRoot);
  const fileName = identity ? `${identity}.sock` : COMPUTER_USE_SOCKET_FILE_NAME;
  const path = join(tempRoot, COMPUTER_USE_SOCKET_DIRECTORY_NAME, fileName);
  if (Buffer.byteLength(path) + 1 <= COMPUTER_USE_SOCKET_PATH_MAX_BYTES) return path;
  // TMPDIR can be long: fall back to a compact per-user directory keyed by it (a path identity, not a security check).
  const tempIdentity = createHash("sha256").update(tempRoot).digest("hex").slice(0, 12);
  return join("/tmp", `comma-cu-${tempIdentity}`, fileName);
}

export function computerUseSocketIdentity(runtimeNamespace: string, runtimeRoot: string): string {
  let root = canonicalRuntimeRoot(runtimeRoot);
  if (!root) {
    const namespace = runtimeNamespace.trim();
    if (!namespace) return "";
    root = `namespace:${namespace}`;
  }
  let label = safeRuntimeNamespace(runtimeNamespace).replace(/^[@\-_.]+|[@\-_.]+$/g, "");
  if (!label) label = "comma";
  label = label.slice(0, SOCKET_LABEL_LENGTH);
  const digest = createHash("sha256").update(root).digest("hex").slice(0, SOCKET_HASH_LENGTH);
  return `${label}-${digest}`;
}

function canonicalRuntimeRoot(value: string): string {
  const trimmed = value.trim();
  if (!trimmed) return "";
  const absolute = resolve(trimmed);
  try {
    return normalize(realpathSync(absolute));
  } catch {
    return absolute;
  }
}

function safeRuntimeNamespace(value: string): string {
  return value
    .trim()
    .replace(/[^a-zA-Z0-9@\-_.]/gu, "_")
    .replace(/^\.+|\.+$/g, "");
}
