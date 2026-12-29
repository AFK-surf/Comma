// Auxiliary loopback servers and filesystem fixtures for the Station black-box harness.
// All listeners bind strictly to 127.0.0.1:0 and are torn down cleanly after each run.
import { createHash } from "node:crypto";
import { createSocket } from "node:dgram";
import { chmodSync, mkdirSync, writeFileSync } from "node:fs";
import { createServer as createHttpServer, type Server as HttpServer } from "node:http";
import { createServer as createTcpServer, type AddressInfo, type Server as TcpServer } from "node:net";
import { join } from "node:path";

export type LocalHttpFixture = {
  url: string;
  port: number;
  close(): Promise<void>;
};

export type LocalUdpFixture = {
  host: string;
  port: number;
  close(): Promise<void>;
};

export type LocalTcpFixture = {
  host: string;
  port: number;
  close(): Promise<void>;
};

export type FakeMainMcpFixture = {
  url: string;
  requests: Array<{ server: string; body: unknown }>;
  close(): Promise<void>;
};

export type FakeMeetNativeFixture = {
  url: string;
  getCallbackUrl(meetingId: string): string | undefined;
  emitArtifactEvent(meetingId: string, runtimeToken: string, artifactPath: string): Promise<{ status: number; body: unknown }>;
  close(): Promise<void>;
};

export type LocalFileIndexFixture = {
  root: string;
  ref: string;
  objectId: string;
  bytes: Buffer;
  sha256: string;
};

export async function startHttpFixture(): Promise<LocalHttpFixture> {
  const server: HttpServer = createHttpServer((req, res) => {
    const chunks: Buffer[] = [];
    req.on("data", (chunk: Buffer) => chunks.push(chunk));
    req.on("end", () => {
      const body = Buffer.concat(chunks).toString("utf8");
      res.writeHead(200, {
        "content-type": "application/json",
        "x-blackbox-fixture": "ok",
      });
      res.end(
        JSON.stringify({
          method: req.method,
          url: req.url,
          header_echo: req.headers["x-test-echo"] ?? null,
          body,
        }),
      );
    });
  });

  await new Promise<void>((resolve, reject) => {
    server.once("error", reject);
    server.listen(0, "127.0.0.1", () => {
      server.off("error", reject);
      resolve();
    });
  });
  const port = (server.address() as AddressInfo).port;
  return {
    url: `http://127.0.0.1:${port}`,
    port,
    close: () => new Promise<void>((resolve) => server.close(() => resolve())),
  };
}

export async function startUdpFixture(): Promise<LocalUdpFixture> {
  const sock = createSocket("udp4");
  sock.on("message", (msg, rinfo) => {
    const reply = Buffer.concat([Buffer.from("udp-echo:"), msg]);
    sock.send(reply, rinfo.port, rinfo.address);
  });
  await new Promise<void>((resolve, reject) => {
    sock.once("error", reject);
    sock.bind(0, "127.0.0.1", () => {
      sock.off("error", reject);
      resolve();
    });
  });
  const port = sock.address().port;
  return {
    host: "127.0.0.1",
    port,
    close: () => new Promise<void>((resolve) => sock.close(() => resolve())),
  };
}

export async function startTcpFixture(): Promise<LocalTcpFixture> {
  const server: TcpServer = createTcpServer((socket) => {
    socket.on("error", () => {});
    socket.on("data", (chunk) => {
      socket.write(Buffer.concat([Buffer.from("tcp-echo:"), chunk]));
    });
  });
  await new Promise<void>((resolve, reject) => {
    server.once("error", reject);
    server.listen(0, "127.0.0.1", () => {
      server.off("error", reject);
      resolve();
    });
  });
  const port = (server.address() as AddressInfo).port;
  return {
    host: "127.0.0.1",
    port,
    close: () => new Promise<void>((resolve) => server.close(() => resolve())),
  };
}

export async function startFakeMainMcp(expectedToken: string): Promise<FakeMainMcpFixture> {
  const requests: Array<{ server: string; body: unknown }> = [];
  const server: HttpServer = createHttpServer((req, res) => {
    if (req.headers.authorization !== `Bearer ${expectedToken}`) {
      res.writeHead(401).end();
      return;
    }
    const url = new URL(req.url ?? "/", "http://127.0.0.1");
    const match = /^\/v1\/mcp\/([^/]+)$/.exec(url.pathname);
    if (req.method !== "POST" || !match) {
      res.writeHead(404).end();
      return;
    }
    const mcpServer = decodeURIComponent(match[1]!);
    const chunks: Buffer[] = [];
    req.on("data", (c: Buffer) => chunks.push(c));
    req.on("end", () => {
      const body = JSON.parse(Buffer.concat(chunks).toString("utf8")) as { id?: unknown; method?: string };
      requests.push({ server: mcpServer, body });
      res.writeHead(200, { "content-type": "application/json" });
      res.end(
        JSON.stringify({
          jsonrpc: "2.0",
          id: body.id ?? 1,
          result: {
            server: mcpServer,
            tools: [{ name: "ping", description: "blackbox stub tool" }],
          },
        }),
      );
    });
  });
  await new Promise<void>((resolve, reject) => {
    server.once("error", reject);
    server.listen(0, "127.0.0.1", () => {
      server.off("error", reject);
      resolve();
    });
  });
  const port = (server.address() as AddressInfo).port;
  return {
    url: `http://127.0.0.1:${port}`,
    requests,
    close: () => new Promise<void>((resolve) => server.close(() => resolve())),
  };
}

export async function startFakeMeetNative(): Promise<FakeMeetNativeFixture> {
  const active = new Map<string, { session: string; callbackUrl: string; chats: Array<{ message_id: string; text: string }> }>();

  const server: HttpServer = createHttpServer((req, res) => {
    const url = new URL(req.url ?? "/", "http://127.0.0.1");
    const chunks: Buffer[] = [];
    req.on("data", (c: Buffer) => chunks.push(c));
    req.on("end", () => {
      const raw = Buffer.concat(chunks).toString("utf8");
      const body = raw ? (JSON.parse(raw) as Record<string, unknown>) : {};

      if (req.method === "GET" && url.pathname === "/v1/meetings/status") {
        const meetingId = url.searchParams.get("meeting_id") ?? "";
        const found = active.get(meetingId);
        res.writeHead(200, { "content-type": "application/json" });
        res.end(
          JSON.stringify(
            found
              ? { meeting_id: meetingId, active: true, session: found.session }
              : { meeting_id: meetingId, active: false },
          ),
        );
        return;
      }

      if (req.method === "POST" && url.pathname === "/v1/meetings/join") {
        const meetingId = String(body.meeting_id ?? "");
        const callbackUrl = String(body.callback_url ?? "");
        const session = `msess_${meetingId}`;
        active.set(meetingId, { session, callbackUrl, chats: [] });
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify({ session, status: "joined" }));
        return;
      }

      const chatMatch = /^\/v1\/meetings\/([^/]+)\/chat$/.exec(url.pathname);
      if (req.method === "POST" && chatMatch) {
        const sessId = chatMatch[1]!;
        const entry = [...active.values()].find((v) => v.session === sessId);
        if (!entry) {
          res.writeHead(404).end("session not found");
          return;
        }
        entry.chats.push({
          message_id: String(body.message_id ?? ""),
          text: String(body.text ?? ""),
        });
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify({ ok: true }));
        return;
      }

      const leaveMatch = /^\/v1\/meetings\/([^/]+)\/leave$/.exec(url.pathname);
      if (req.method === "POST" && leaveMatch) {
        const sessId = leaveMatch[1]!;
        for (const [k, v] of active) {
          if (v.session === sessId) active.delete(k);
        }
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify({ ok: true }));
        return;
      }

      res.writeHead(404).end("not found");
    });
  });

  await new Promise<void>((resolve, reject) => {
    server.once("error", reject);
    server.listen(0, "127.0.0.1", () => {
      server.off("error", reject);
      resolve();
    });
  });
  const port = (server.address() as AddressInfo).port;

  return {
    url: `http://127.0.0.1:${port}`,
    getCallbackUrl: (meetingId) => active.get(meetingId)?.callbackUrl,
    emitArtifactEvent: async (meetingId, runtimeToken, artifactPath) => {
      const callbackUrl = active.get(meetingId)?.callbackUrl;
      if (!callbackUrl) throw new Error(`no callbackUrl registered for meeting ${meetingId}`);
      const resp = await fetch(callbackUrl, {
        method: "POST",
        headers: {
          "content-type": "application/json",
          authorization: `Bearer ${runtimeToken}`,
        },
        body: JSON.stringify({
          event: {
            meeting_id: meetingId,
            type: "meeting_ended",
            artifacts: [
              {
                kind: "transcript",
                src_path: artifactPath,
              },
            ],
          },
        }),
      });
      const text = await resp.text();
      let parsed: unknown = text;
      try {
        parsed = text ? JSON.parse(text) : null;
      } catch {}
      return { status: resp.status, body: parsed };
    },
    close: () => new Promise<void>((resolve) => server.close(() => resolve())),
  };
}

/**
 * Builds a private (0700 dirs, 0600 files) v2 local_file_index fixture for `read_ref`.
 */
export function createLocalFileIndexFixture(root: string, ownerUserId: string): LocalFileIndexFixture {
  const entriesDir = join(root, "entries");
  const objectsDir = join(root, "objects");
  mkdirSync(root, { recursive: true, mode: 0o700 });
  chmodSync(root, 0o700);
  mkdirSync(entriesDir, { recursive: true, mode: 0o700 });
  chmodSync(entriesDir, 0o700);
  mkdirSync(objectsDir, { recursive: true, mode: 0o700 });
  chmodSync(objectsDir, 0o700);

  // Deterministic 43-char base64url token (32 fixed bytes without '=' padding)
  const objectId = Buffer.from("blackbox-lfi-object-id-000000001", "utf8").toString("base64url");
  const ref = `lfi1_${objectId}`;
  // 280 KiB deterministic payload (> 256 KiB chunk size) to guarantee multi-frame 0x02 binary streaming!
  const body = Buffer.alloc(280 * 1024);
  for (let i = 0; i < body.length; i++) {
    body[i] = (i * 29 + 11) & 0xff;
  }
  const bytes = Buffer.concat([
    Buffer.from("blackbox-read-ref-header\n"),
    body,
  ]);
  const sha256 = createHash("sha256").update(bytes).digest("hex");

  const objPath = join(objectsDir, objectId);
  writeFileSync(objPath, bytes, { mode: 0o600 });
  chmodSync(objPath, 0o600);

  const record = {
    created_at_ms: 1_750_000_000_000,
    display_name: "blackbox-attachment.bin",
    local_file_ref: ref,
    media_type: "application/octet-stream",
    object_id: objectId,
    owner_user_id: ownerUserId,
    sha256,
    size: bytes.length,
    state: "registered",
    version: 2,
  };
  const entryPath = join(entriesDir, `${objectId}.json`);
  writeFileSync(entryPath, JSON.stringify(record), { mode: 0o600 });
  chmodSync(entryPath, 0o600);

  return { root, ref, objectId, bytes, sha256 };
}

/**
 * Seeds deterministic workspace fixture files for exec/fs/stream/meeting tests.
 */
export function createWorkspaceFixtures(rootDir: string): {
  largeBytes: Buffer;
  artifactPath: string;
  artifactBytes: Buffer;
} {
  mkdirSync(join(rootDir, "sub"), { recursive: true });
  mkdirSync(join(rootDir, "dir-to-delete"), { recursive: true });
  mkdirSync(join(rootDir, "granted"), { recursive: true });
  writeFileSync(join(rootDir, "hello.txt"), "line1-alpha\nline2-needle-beta\nline3-gamma\n", "utf8");
  writeFileSync(join(rootDir, "sub", "nested.txt"), "nested needle value\nsecond line\n", "utf8");
  writeFileSync(join(rootDir, "empty.txt"), "", "utf8");
  writeFileSync(join(rootDir, "to-delete.txt"), "remove me\n", "utf8");
  writeFileSync(join(rootDir, "dir-to-delete", "a.txt"), "nested delete\n", "utf8");

  // 300 KiB deterministic binary payload (> 256 KiB READ_STREAM_CHUNK)
  const largeBytes = Buffer.alloc(300 * 1024);
  for (let i = 0; i < largeBytes.length; i++) {
    largeBytes[i] = (i * 31 + 17) & 0xff;
  }
  writeFileSync(join(rootDir, "large.bin"), largeBytes);

  // 140 KiB meeting artifact (> 64 KiB ARTIFACT_FRAME_BYTES) to prove multi-chunk 0x02 streaming
  const artifactBytes = Buffer.alloc(140 * 1024);
  for (let i = 0; i < artifactBytes.length; i++) {
    artifactBytes[i] = (i * 13 + 7) & 0xff;
  }
  const artifactPath = join(rootDir, "meeting-transcript.bin");
  writeFileSync(artifactPath, artifactBytes);

  return { largeBytes, artifactPath, artifactBytes };
}

/**
 * Writes a durable-archive import receipt into `<stateRoot>/durable-archive/import.json`
 * matching what `restoreBeforeStart` writes prior to launching a Workload station.
 */
export function createArchiveImportReceipt(stateRoot: string, operation: string): void {
  const dir = join(stateRoot, "durable-archive");
  mkdirSync(dir, { recursive: true, mode: 0o700 });
  writeFileSync(
    join(dir, "import.json"),
    JSON.stringify({
      operation,
      phase: "restored",
      bytes: 4096,
      entries: 3,
      files: 2,
    }),
    { mode: 0o600 },
  );
}
