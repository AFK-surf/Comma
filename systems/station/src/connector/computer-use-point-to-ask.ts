// The desktop rotates the token on restart. Read the pipe name and token together for each request.
import { closeSync, constants, fstatSync, lstatSync, openSync, readSync } from "node:fs";
import { createConnection, type Socket } from "node:net";
import { dirname, join } from "node:path";
import { wall } from "../ops/fibers.ts";

type Pairing = { socketPath: string; token: string; physicalCoords: boolean };
type Fields = Record<string, unknown>;
const missing = "Point to Ask bridge pairing file was not found (ensure Point to Ask is enabled in Comma).";
const unsafeFile = "Point to Ask bridge pairing file must be a regular file owned by the current user.";
const malformed = "Point to Ask bridge pairing file is malformed.";
const invalidReply = "Failed to decode Point to Ask bridge response.";
const submitTimeout = "submit timed out after sending; check Point-to-Ask state before retrying";
const maxResponseBytes = 256 * 1024;

function decode(bytes: Buffer, message: string): Fields {
  try {
    const value: unknown = JSON.parse(new TextDecoder("utf-8", { fatal: true, ignoreBOM: true }).decode(bytes));
    if (value && typeof value === "object" && !Array.isArray(value)) return value as Fields;
  } catch {
    // A parse diagnostic can quote the bearer token.
  }
  throw new Error(message);
}

function loadPairing(runtimeDir: string): Pairing {
  if (!runtimeDir.trim()) throw new Error(missing);
  const file = join(runtimeDir, "point-to-ask-bridge.json");
  let fd: number | undefined;
  let bytes: Buffer;
  try {
    // lstat rejects symlinks and Windows junctions. Node exposes neither GetSecurityInfo
    // nor GetNamedPipeServerProcessId. The default Pion Station also verifies the Windows
    // owner, protected DACL and connected pipe PID without launching a helper process.
    const dir = dirname(file);
    const parent = lstatSync(dir, { bigint: true });
    if (parent.isSymbolicLink() || !parent.isDirectory()) throw new Error(unsafeFile);
    const before = lstatSync(file, { bigint: true });
    if (before.isSymbolicLink() || !before.isFile()) throw new Error(unsafeFile);
    fd = openSync(file, constants.O_RDONLY | (constants.O_NOFOLLOW ?? 0) | (constants.O_NONBLOCK ?? 0));
    const info = fstatSync(fd, { bigint: true });
    const after = lstatSync(dir, { bigint: true });
    if (!after.isDirectory() || after.dev !== parent.dev || after.ino !== parent.ino ||
        !info.isFile() || info.dev !== before.dev || info.ino !== before.ino ||
        (process.getuid && info.uid !== BigInt(process.getuid()))) throw new Error(unsafeFile);
    if (!info.size || info.size > 4096n) throw new Error(malformed);
    bytes = Buffer.alloc(Number(info.size));
    if (readSync(fd, bytes) !== bytes.length) throw new Error(malformed);
  } catch (err) {
    if ((err as NodeJS.ErrnoException).code === "ENOENT") throw new Error(missing);
    throw new Error((err as Error).message === malformed ? malformed : unsafeFile);
  } finally {
    if (fd !== undefined) closeSync(fd);
  }
  const { socketPath, token, pid, physicalCoords = false } = decode(bytes, malformed);
  if (typeof physicalCoords !== "boolean") throw new Error(malformed);
  if (typeof socketPath !== "string" || !/^\\\\\.\\pipe\\comma-pta-[0-9a-fA-F]{24}$/.test(socketPath) ||
      typeof token !== "string" || !/^[0-9a-fA-F]{64}$/.test(token)) throw new Error(malformed);
  if (typeof pid !== "number" || !Number.isInteger(pid) || pid <= 0 || pid > 0x7fffffff) {
    throw new Error("Point to Ask bridge pairing file has an invalid pid.");
  }
  try {
    process.kill(pid, 0);
  } catch (err) {
    if ((err as NodeJS.ErrnoException).code !== "EPERM") throw new Error(`Point to Ask host process (pid ${pid}) is not running.`);
  }
  return { socketPath, token, physicalCoords };
}

export function pointToAskAvailable(runtimeDir: string): boolean {
  try {
    loadPairing(runtimeDir);
    return true;
  } catch {
    return false;
  }
}

// Mirror ComputerUseActions.formatPointToAskOutput. Preserve the desktop state for structured callers.
function result(op: string, bytes: Buffer): Fields {
  const { ok, error, message, state } = decode(bytes, invalidReply);
  if (typeof ok !== "boolean" || (error != null && typeof error !== "string") || (message != null && typeof message !== "string")) {
    throw new Error(invalidReply);
  }
  const fields: Fields = { ok };
  const lines = [`Point to Ask (${op})`];
  if (state != null) {
    const s = state as Fields;
    if (typeof s.active !== "boolean" || typeof s.enabled !== "boolean") throw new Error(invalidReply);
    fields.state = s;
    const line = (key: string, value: unknown) => {
      if (value == null || value === "") return;
      if (typeof value !== "string") throw new Error(invalidReply);
      lines.push(`  ${key}: ${value}`);
    };
    const flag = (key: string, value: unknown) => {
      if (value == null) return;
      if (typeof value !== "boolean") throw new Error(invalidReply);
      line(key, value ? "yes" : "no");
    };
    flag("Active", s.active);
    line("Mode", s.mode);
    flag("Found", s.found);
    if (s.bundleId != null && typeof s.bundleId !== "string") throw new Error(invalidReply);
    if (s.appName && typeof s.appName === "string") line("App", s.appName + (s.bundleId ? ` (${s.bundleId})` : ""));
    else if (s.appName != null && s.appName !== "") throw new Error(invalidReply);
    line("Summary", s.summary);
    if (s.bounds != null) {
      const bounds = s.bounds as Fields;
      line("Bounds", ["x", "y", "w", "h"].map((key) => {
        const n = bounds[key];
        if (typeof n !== "number" || !Number.isFinite(n)) throw new Error(invalidReply);
        return `${key}=${n.toFixed(1)}`;
      }).join(", "));
    }
    if (s.protectedTarget !== false) flag("Protected", s.protectedTarget);
    if (s.editableTarget != null) {
      const mode = (s.editableTarget as Fields).mode;
      if (typeof mode !== "string") throw new Error(invalidReply);
      line("Editable", mode);
    }
    line("Status", s.status);
    if (s.messagesCount != null) {
      if (!Number.isSafeInteger(s.messagesCount)) throw new Error(invalidReply);
      line("Messages", String(s.messagesCount));
    }
    line("RegionNotice", s.regionNotice);
  }
  if (ok) return { ...fields, text: lines.join("\n") };
  const code = error?.trim() || "point_to_ask_failed";
  const detail = message?.trim();
  fields.error = op === "submit" && code === "timeout_in_flight" ? submitTimeout : detail ? `${code}: ${detail}` : code;
  fields.interrupted = false;
  return fields;
}

/** One connection and one deadline per call. A submit must never be replayed on a slow or broken pipe. */
export function sendPointToAsk(
  runtimeDir: string,
  request: Fields,
  signal: AbortSignal,
  after = wall.after,
  connect: (path: string) => Socket = createConnection,
): Promise<Fields> {
  signal.throwIfAborted();
  // JSON would encode an overflow as null. A select without coordinates uses the current target.
  for (const key of ["x", "y", "w", "h"]) {
    if (key in request && !Number.isFinite(request[key])) throw new Error("Point to Ask requires finite screen coordinates.");
  }
  const { socketPath, token, physicalCoords } = loadPairing(runtimeDir);
  if (request.coordinateSpace === "physical" && !physicalCoords) {
    throw new Error("Update Comma Desktop to use Windows snapshot coordinates with Point to Ask, or omit snapshot_id and use logical screen coordinates (DIP).");
  }
  const line = Buffer.from(JSON.stringify({ ...request, token }) + "\n");
  if (line.length > 65536 + 1) throw new Error("Point to Ask bridge request exceeded maximum line length.");
  return new Promise((resolve, reject) => {
    const socket = connect(socketPath);
    let done = false;
    let sent = false;
    let connected = false;
    const response = Buffer.allocUnsafe(maxResponseBytes);
    let used = 0;
    const abort = () => finish(signal.reason);
    const finish = (err?: Error) => {
      if (done) return;
      done = true;
      cancelTimer();
      signal.removeEventListener("abort", abort);
      socket.destroy();
      if (err) return reject(err);
      if (!used) return reject(new Error("Point to Ask bridge closed the connection without a response."));
      try {
        resolve(result(String(request.op), response.subarray(0, used)));
      } catch (error) {
        reject(error);
      }
    };
    const cancelTimer = after(15_000, () => finish(new Error(
      !connected ? "Timed out connecting to Point to Ask bridge." :
      !sent ? "Timed out writing to Point to Ask bridge." :
      request.op === "submit" ? submitTimeout : "Timed out waiting for Point to Ask bridge response.",
    )));
    signal.addEventListener("abort", abort, { once: true });
    socket.once("connect", () => {
      if (done) return;
      connected = true;
      socket.write(line, (err) => {
        if (err) finish(new Error("Failed to write to Point to Ask bridge."));
        else sent = true;
      });
    });
    socket.on("data", (chunk: Buffer) => {
      if (done) return;
      const lf = chunk.indexOf(10);
      const count = lf === -1 ? chunk.length : lf;
      if (used + count > maxResponseBytes) return finish(new Error("Point to Ask bridge response exceeded maximum line length."));
      chunk.copy(response, used, 0, count);
      used += count;
      if (lf !== -1) finish();
    });
    socket.once("end", () => finish());
    socket.once("close", () => finish());
    socket.on("error", () => finish(new Error(connected ? "Failed to read from Point to Ask bridge." : "Failed to connect to Point to Ask bridge.")));
  });
}
