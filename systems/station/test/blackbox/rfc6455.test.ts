// Zero-dependency tests for the RFC 6455 WebSocket server and FakeSalixServer integration.
// Strictly event-driven using Node 24 built-ins only (no timers, clocks, or external packages).
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { createServer, type Server } from "node:http";
import { connect as tcpConnect, type AddressInfo, type Socket as NetSocket } from "node:net";
import test from "node:test";
import { FakeSalixServer } from "./fake-salix.ts";
import { Rfc6455Server, type Rfc6455Socket } from "./rfc6455.ts";

const WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
const FIXED_MASK = Buffer.from([0x13, 0x37, 0x42, 0x99]);
const FIXED_KEY = Buffer.from("0123456789abcdef").toString("base64");

function encodeClientFrame(
  opcode: number,
  payload: Buffer,
  options: { fin?: boolean; masked?: boolean; mask?: Buffer; rsv?: number } = {},
): Buffer {
  const fin = options.fin ?? true;
  const masked = options.masked ?? true;
  const mask = options.mask ?? FIXED_MASK;
  const rsv = options.rsv ?? 0;
  const len = payload.length;

  let headerLen = 2;
  if (len >= 126 && len <= 0xffff) headerLen = 4;
  else if (len > 0xffff) headerLen = 10;
  if (masked) headerLen += 4;

  const frame = Buffer.allocUnsafe(headerLen + len);
  frame[0] = (fin ? 0x80 : 0x00) | (rsv & 0x70) | (opcode & 0x0f);
  const maskBit = masked ? 0x80 : 0x00;
  let offset = 2;
  if (len < 126) {
    frame[1] = maskBit | len;
  } else if (len <= 0xffff) {
    frame[1] = maskBit | 126;
    frame.writeUInt16BE(len, 2);
    offset = 4;
  } else {
    frame[1] = maskBit | 127;
    frame.writeBigUInt64BE(BigInt(len), 2);
    offset = 10;
  }

  if (masked) {
    mask.copy(frame, offset);
    offset += 4;
    for (let i = 0; i < len; i++) {
      frame[offset + i] = payload[i]! ^ mask[i & 3]!;
    }
  } else {
    payload.copy(frame, offset);
  }
  return frame;
}

type DecodedServerFrame = {
  fin: boolean;
  opcode: number;
  payload: Buffer;
};

class RawFrameReader {
  private readonly socket: NetSocket;
  private buffer: Buffer = Buffer.alloc(0);
  private headerParsed = false;
  private headers = "";
  private readonly waiters: Array<{
    predicate: () => boolean;
    resolve: () => void;
    reject: (err: Error) => void;
  }> = [];
  private endedError: Error | null = null;

  constructor(socket: NetSocket) {
    this.socket = socket;
    socket.on("data", (chunk) => {
      this.buffer = this.buffer.length === 0 ? chunk : Buffer.concat([this.buffer, chunk]);
      this.notify();
    });
    socket.on("error", (err) => {
      this.endedError = err;
      this.notify();
    });
    socket.on("close", () => {
      if (!this.endedError) this.endedError = new Error("socket closed");
      this.notify();
    });
  }

  private notify(): void {
    for (let i = this.waiters.length - 1; i >= 0; i--) {
      const w = this.waiters[i]!;
      if (w.predicate()) {
        this.waiters.splice(i, 1);
        w.resolve();
      } else if (this.endedError) {
        this.waiters.splice(i, 1);
        w.reject(this.endedError);
      }
    }
  }

  private waitFor(predicate: () => boolean): Promise<void> {
    if (predicate()) return Promise.resolve();
    if (this.endedError) return Promise.reject(this.endedError);
    return new Promise((resolve, reject) => {
      this.waiters.push({ predicate, resolve, reject });
    });
  }

  async readHttpHead(): Promise<string> {
    if (this.headerParsed) return this.headers;
    await this.waitFor(() => this.buffer.indexOf("\r\n\r\n") >= 0);
    const idx = this.buffer.indexOf("\r\n\r\n");
    this.headers = this.buffer.subarray(0, idx).toString("latin1");
    this.buffer = this.buffer.subarray(idx + 4);
    this.headerParsed = true;
    return this.headers;
  }

  async readFrame(): Promise<DecodedServerFrame> {
    await this.waitFor(() => {
      if (this.buffer.length < 2) return false;
      const len7 = this.buffer[1]! & 0x7f;
      let headerLen = 2;
      let payloadLen = len7;
      if (len7 === 126) {
        if (this.buffer.length < 4) return false;
        headerLen = 4;
        payloadLen = this.buffer.readUInt16BE(2);
      } else if (len7 === 127) {
        if (this.buffer.length < 10) return false;
        headerLen = 10;
        payloadLen = Number(this.buffer.readBigUInt64BE(2));
      }
      return this.buffer.length >= headerLen + payloadLen;
    });

    const b0 = this.buffer[0]!;
    const b1 = this.buffer[1]!;
    assert.equal(b1 & 0x80, 0, "server frames must be unmasked");
    const len7 = b1 & 0x7f;
    let headerLen = 2;
    let payloadLen = len7;
    if (len7 === 126) {
      headerLen = 4;
      payloadLen = this.buffer.readUInt16BE(2);
    } else if (len7 === 127) {
      headerLen = 10;
      payloadLen = Number(this.buffer.readBigUInt64BE(2));
    }
    const payload = Buffer.from(this.buffer.subarray(headerLen, headerLen + payloadLen));
    this.buffer = this.buffer.subarray(headerLen + payloadLen);
    return { fin: (b0 & 0x80) !== 0, opcode: b0 & 0x0f, payload };
  }
}

async function startRfcServer(
  options: { maxPayloadBytes?: number; onConnection?: (ws: Rfc6455Socket) => void } = {},
): Promise<{
  httpServer: Server;
  wss: Rfc6455Server;
  port: number;
  waitConnection: () => Promise<Rfc6455Socket>;
  close: () => Promise<void>;
}> {
  const httpServer = createServer((_req, res) => {
    res.writeHead(404).end("not found");
  });
  const wss = new Rfc6455Server({ maxPayloadBytes: options.maxPayloadBytes });
  const connections: Rfc6455Socket[] = [];
  const waiters: Array<(ws: Rfc6455Socket) => void> = [];

  httpServer.on("upgrade", (req, socket, head) => {
    socket.on("error", () => {});
    wss.handleUpgrade(req, socket, head, (ws) => {
      options.onConnection?.(ws);
      connections.push(ws);
      const next = waiters.shift();
      if (next) next(ws);
    });
  });

  await new Promise<void>((resolve, reject) => {
    httpServer.once("error", reject);
    httpServer.listen(0, "127.0.0.1", () => {
      httpServer.off("error", reject);
      resolve();
    });
  });
  const port = (httpServer.address() as AddressInfo).port;

  return {
    httpServer,
    wss,
    port,
    waitConnection: () => {
      const existing = connections.shift();
      if (existing) return Promise.resolve(existing);
      return new Promise((resolve) => waiters.push(resolve));
    },
    close: async () => {
      await new Promise<void>((resolve) => wss.close(() => resolve()));
      await new Promise<void>((resolve) => httpServer.close(() => resolve()));
    },
  };
}

async function connectRawUpgrade(
  port: number,
  path = "/ws",
  headers: Record<string, string> = {},
): Promise<{ socket: NetSocket; reader: RawFrameReader; head: string }> {
  const socket = tcpConnect({ host: "127.0.0.1", port });
  await new Promise<void>((resolve, reject) => {
    socket.once("connect", () => resolve());
    socket.once("error", reject);
  });
  const reader = new RawFrameReader(socket);
  const lines = [
    `GET ${path} HTTP/1.1`,
    `Host: 127.0.0.1:${port}`,
    "Upgrade: websocket",
    "Connection: Upgrade",
    `Sec-WebSocket-Key: ${FIXED_KEY}`,
    "Sec-WebSocket-Version: 13",
    ...Object.entries(headers).map(([k, v]) => `${k}: ${v}`),
    "",
    "",
  ];
  socket.write(lines.join("\r\n"));
  const head = await reader.readHttpHead();
  return { socket, reader, head };
}

test("Rfc6455Server interoperates with Node 24 global WebSocket for JSON, small/medium/large binary frames, and clean close", async () => {
  const srv = await startRfcServer();
  try {
    const serverConnPromise = srv.waitConnection();
    const client = new WebSocket(`ws://127.0.0.1:${srv.port}/v1/connect`);
    client.binaryType = "arraybuffer";

    const receivedOnServer: Array<{ data: Buffer; isBinary: boolean }> = [];
    const serverClosePromise = new Promise<{ code: number; reason: string }>((resolve) => {
      void serverConnPromise.then((ws) => {
        ws.on("error", () => {});
        ws.on("message", (data, isBinary) => {
          receivedOnServer.push({ data, isBinary });
          if (isBinary) {
            ws.send(data, { binary: true });
          } else {
            ws.send(data.toString("utf8"));
          }
        });
        ws.on("close", (code, reason) => {
          resolve({ code, reason: reason.toString("utf8") });
        });
      });
    });

    await new Promise<void>((resolve, reject) => {
      client.addEventListener("open", () => resolve(), { once: true });
      client.addEventListener("error", () => reject(new Error("client ws error")), { once: true });
    });

    const serverWs = await serverConnPromise;
    assert.ok(serverWs);

    const expectClientMessage = (): Promise<MessageEvent> =>
      new Promise((resolve) => client.addEventListener("message", (ev) => resolve(ev), { once: true }));

    // Text JSON frame
    const jsonPayload = JSON.stringify({ type: "hello", seq: 1, nested: { ok: true } });
    const textPromise = expectClientMessage();
    client.send(jsonPayload);
    const textEv = await textPromise;
    assert.equal(textEv.data, jsonPayload);

    // Small (<126), medium (126..65535), and large (>65535, 64-bit length) binary frames
    const sizes = [0, 42, 125, 126, 3000, 65535, 65536, 131072 + 19];
    for (const size of sizes) {
      const payload = Buffer.allocUnsafe(size);
      for (let i = 0; i < size; i++) payload[i] = (i * 31 + 7) & 0xff;
      const binPromise = expectClientMessage();
      client.send(payload);
      const binEv = await binPromise;
      assert.ok(binEv.data instanceof ArrayBuffer);
      assert.deepEqual(Buffer.from(binEv.data), payload, `binary mismatch for size=${size}`);
    }

    assert.equal(receivedOnServer.length, 1 + sizes.length);
    assert.equal(receivedOnServer[0]!.isBinary, false);
    for (let i = 0; i < sizes.length; i++) {
      assert.equal(receivedOnServer[i + 1]!.isBinary, true);
      assert.equal(receivedOnServer[i + 1]!.data.length, sizes[i]);
    }

    // Client-initiated close with code + UTF-8 reason
    const clientClosePromise = new Promise<{ code: number; reason: string }>((resolve) => {
      client.addEventListener("close", (ev) => resolve({ code: ev.code, reason: ev.reason }), { once: true });
    });
    client.close(1000, "done-ok");

    const [serverClose, clientClose] = await Promise.all([serverClosePromise, clientClosePromise]);
    assert.equal(serverClose.code, 1000);
    assert.equal(serverClose.reason, "done-ok");
    assert.equal(clientClose.code, 1000);
    assert.equal(clientClose.reason, "done-ok");
  } finally {
    await srv.close();
  }
});

test("Rfc6455Socket terminate() destroys socket and emits close exactly once with code 1006", async () => {
  const srv = await startRfcServer();
  try {
    const connPromise = srv.waitConnection();
    const client = new WebSocket(`ws://127.0.0.1:${srv.port}/v1/connect`);
    await new Promise<void>((resolve, reject) => {
      client.addEventListener("open", () => resolve(), { once: true });
      client.addEventListener("error", () => reject(new Error("client ws error")), { once: true });
    });
    const serverWs = await connPromise;

    const closeEvents: Array<{ code: number; reason: Buffer }> = [];
    const closePromise = new Promise<void>((resolve) => {
      serverWs.on("close", (code, reason) => {
        closeEvents.push({ code, reason });
        resolve();
      });
    });
    const clientClosed = new Promise<void>((resolve) => {
      client.addEventListener("close", () => resolve(), { once: true });
    });

    serverWs.terminate();
    serverWs.terminate();
    await Promise.all([closePromise, clientClosed]);
    assert.equal(closeEvents.length, 1);
    assert.equal(closeEvents[0]!.code, 1006);
    assert.equal(closeEvents[0]!.reason.length, 0);
  } finally {
    await srv.close();
  }
});

test("Rfc6455Server handles fragmented continuation frames with interleaved Ping, coalesced frames, pipelined upgrade head, and byte-by-byte delivery", async () => {
  const received: Array<{ data: Buffer; isBinary: boolean }> = [];
  let messageWaiter: (() => void) | null = null;
  const waitMessageCount = (target: number): Promise<void> => {
    if (received.length >= target) return Promise.resolve();
    return new Promise((resolve) => {
      const check = () => {
        if (received.length >= target) {
          messageWaiter = null;
          resolve();
        }
      };
      messageWaiter = check;
    });
  };
  const srv = await startRfcServer({
    onConnection: (ws) => {
      ws.on("error", () => {});
      ws.on("message", (data, isBinary) => {
        received.push({ data, isBinary });
        messageWaiter?.();
      });
    },
  });
  try {
    const connPromise = srv.waitConnection();
    const expectedAccept = createHash("sha1").update(FIXED_KEY + WS_GUID).digest("base64");

    // Pipeline a masked text frame right behind the HTTP upgrade request so `head` is non-empty.
    const socket = tcpConnect({ host: "127.0.0.1", port: srv.port });
    await new Promise<void>((resolve, reject) => {
      socket.once("connect", () => resolve());
      socket.once("error", reject);
    });
    const reader = new RawFrameReader(socket);

    const headFrame = encodeClientFrame(0x1, Buffer.from("pipelined-head"));
    const upgradeReq = Buffer.from(
      [
        "GET /v1/connect HTTP/1.1",
        `Host: 127.0.0.1:${srv.port}`,
        "uPgRaDe: WeBsOcKeT",
        "Connection: keep-alive, Upgrade",
        `Sec-WebSocket-Key: ${FIXED_KEY}`,
        "Sec-WebSocket-Version: 13",
        "",
        "",
      ].join("\r\n"),
      "latin1",
    );
    socket.write(Buffer.concat([upgradeReq, headFrame]));

    await connPromise;

    const respHead = await reader.readHttpHead();
    assert.match(respHead, /^HTTP\/1\.1 101 Switching Protocols\r\n/);
    assert.ok(respHead.includes(`Sec-WebSocket-Accept: ${expectedAccept}`));

    // Pipelined frame in `head` must arrive immediately as message #1.
    await waitMessageCount(1);
    assert.equal(received[0]!.isBinary, false);
    assert.equal(received[0]!.data.toString("utf8"), "pipelined-head");

    // Fragmented binary message with an interleaved Ping in the middle + coalesced text frames.
    const frag1 = encodeClientFrame(0x2, Buffer.from("part-1-"), { fin: false });
    const ping = encodeClientFrame(0x9, Buffer.from("mid-ping"));
    const frag2 = encodeClientFrame(0x0, Buffer.from("part-2-"), { fin: false });
    const frag3 = encodeClientFrame(0x0, Buffer.from("part-3"), { fin: true });
    const gluedA = encodeClientFrame(0x1, Buffer.from("glued-A"));
    const gluedB = encodeClientFrame(0x1, Buffer.from("glued-B"));

    socket.write(Buffer.concat([frag1, ping, frag2, frag3, gluedA, gluedB]));

    const pongFrame = await reader.readFrame();
    assert.equal(pongFrame.opcode, 0xa);
    assert.equal(pongFrame.payload.toString("utf8"), "mid-ping");

    await waitMessageCount(4);
    assert.equal(received[1]!.isBinary, true);
    assert.equal(received[1]!.data.toString("utf8"), "part-1-part-2-part-3");
    assert.equal(received[2]!.isBinary, false);
    assert.equal(received[2]!.data.toString("utf8"), "glued-A");
    assert.equal(received[3]!.isBinary, false);
    assert.equal(received[3]!.data.toString("utf8"), "glued-B");

    // Byte-by-byte fragmented TCP delivery (no timers, queued sequentially).
    const trickle = encodeClientFrame(0x1, Buffer.from("byte-by-byte-json-check"));
    for (let i = 0; i < trickle.length; i++) {
      socket.write(trickle.subarray(i, i + 1));
    }
    await waitMessageCount(5);
    assert.equal(received[4]!.isBinary, false);
    assert.equal(received[4]!.data.toString("utf8"), "byte-by-byte-json-check");

    // Pong frame from client must be ignored cleanly.
    socket.write(encodeClientFrame(0xa, Buffer.from("unsolicited-pong")));
    socket.write(encodeClientFrame(0x1, Buffer.from("after-pong")));
    await waitMessageCount(6);
    assert.equal(received[5]!.data.toString("utf8"), "after-pong");

    socket.destroy();
  } finally {
    await srv.close();
  }
});

test("Rfc6455Server emits close(1006) once when client ends or destroys TCP without a Close frame", async () => {
  const srv = await startRfcServer();
  try {
    const c1 = await connectRawUpgrade(srv.port);
    const ws1 = await srv.waitConnection();
    const closes1: number[] = [];
    const closed1 = new Promise<void>((resolve) => {
      ws1.on("close", (code) => {
        closes1.push(code);
        resolve();
      });
    });
    c1.socket.end();
    await closed1;
    assert.deepEqual(closes1, [1006]);

    const c2 = await connectRawUpgrade(srv.port);
    const ws2 = await srv.waitConnection();
    const closes2: number[] = [];
    const closed2 = new Promise<void>((resolve) => {
      ws2.on("close", (code) => {
        closes2.push(code);
        resolve();
      });
    });
    c2.socket.destroy();
    await closed2;
    assert.deepEqual(closes2, [1006]);
  } finally {
    await srv.close();
  }
});

test("Rfc6455Server rejects unmasked client frames with 1002 and enforces maxPayloadBytes with 1009", async () => {
  const srv = await startRfcServer({ maxPayloadBytes: 64 });
  try {
    // Unmasked client frame -> Close 1002 per RFC 6455 §5.1
    const c1 = await connectRawUpgrade(srv.port);
    const ws1 = await srv.waitConnection();
    const ws1Closed = new Promise<number>((resolve) => ws1.once("close", (code) => resolve(code)));
    c1.socket.write(encodeClientFrame(0x1, Buffer.from("unmasked"), { masked: false }));
    const close1 = await c1.reader.readFrame();
    assert.equal(close1.opcode, 0x8);
    assert.equal(close1.payload.readUInt16BE(0), 1002);
    assert.equal(await ws1Closed, 1002);
    c1.socket.destroy();

    // Oversized client frame -> Close 1009
    const c2 = await connectRawUpgrade(srv.port);
    const ws2 = await srv.waitConnection();
    const ws2Closed = new Promise<number>((resolve) => ws2.once("close", (code) => resolve(code)));
    c2.socket.write(encodeClientFrame(0x2, Buffer.alloc(65, 0xaa)));
    const close2 = await c2.reader.readFrame();
    assert.equal(close2.opcode, 0x8);
    assert.equal(close2.payload.readUInt16BE(0), 1009);
    assert.equal(await ws2Closed, 1009);
    c2.socket.destroy();

    // Invalid upgrade header -> HTTP 400
    const badSocket = tcpConnect({ host: "127.0.0.1", port: srv.port });
    await new Promise<void>((resolve, reject) => {
      badSocket.once("connect", () => resolve());
      badSocket.once("error", reject);
    });
    const badReader = new RawFrameReader(badSocket);
    badSocket.write(
      `GET /ws HTTP/1.1\r\nHost: 127.0.0.1:${srv.port}\r\nUpgrade: h2c\r\nConnection: Upgrade\r\nSec-WebSocket-Key: ${FIXED_KEY}\r\n\r\n`,
    );
    const badHead = await badReader.readHttpHead();
    assert.match(badHead, /^HTTP\/1\.1 400 Bad Request\r\n/);
    badSocket.destroy();
  } finally {
    await srv.close();
  }
});

test("FakeSalixServer end-to-end: rejects 404/401, completes connected handshake, heartbeat, and binary stream frame", async () => {
  const salix = new FakeSalixServer({ token: "tok_rfc_test_1", profile: "desktop_instance" });
  try {
    const httpUrl = await salix.start();
    const port = Number(new URL(httpUrl).port);

    // 404 wrong path
    const wrongPath = await connectRawUpgrade(port, "/wrong-path", {
      Authorization: "Bearer tok_rfc_test_1",
    });
    assert.match(wrongPath.head, /^HTTP\/1\.1 404 Not Found\r\n/);
    wrongPath.socket.destroy();

    // 401 wrong token
    const wrongAuth = await connectRawUpgrade(port, "/v1/connect", {
      Authorization: "Bearer wrong-token",
    });
    assert.match(wrongAuth.head, /^HTTP\/1\.1 401 Unauthorized\r\n/);
    wrongAuth.socket.destroy();
    assert.equal(salix.rejectedRequests.length, 2);
    assert.equal(salix.rejectedRequests[0]!.status, 404);
    assert.equal(salix.rejectedRequests[1]!.status, 401);

    // Valid upgrade -> receives `connected` frame -> replies metadata -> heartbeat + RPC roundtrip
    const client = new WebSocket(`${httpUrl.replace(/^http/, "ws")}/v1/connect`, {
      headers: { Authorization: "Bearer tok_rfc_test_1" },
    } as unknown as string[]);
    client.binaryType = "arraybuffer";

    const firstMsgPromise = new Promise<MessageEvent>((resolve) => {
      client.addEventListener("message", (ev) => resolve(ev), { once: true });
    });
    const [connectedEv, serverConn] = await Promise.all([firstMsgPromise, salix.waitForConnection()]);
    const connected = JSON.parse(String(connectedEv.data)) as Record<string, unknown>;
    assert.equal(connected.type, "connected");
    assert.equal(connected.binary_streams, true);

    client.send(JSON.stringify({ type: "metadata", capabilities: { engine: "pion", scope: "full" } }));
    const meta = await serverConn.waitForMetadata();
    assert.equal(meta.type, "metadata");
    assert.equal(meta.capabilities?.engine, "pion");

    // Heartbeat roundtrip
    const hbReplyPromise = new Promise<MessageEvent>((resolve) => {
      client.addEventListener("message", (ev) => resolve(ev), { once: true });
    });
    const hbDone = serverConn.heartbeat();
    const hbEv = await hbReplyPromise;
    assert.deepEqual(JSON.parse(String(hbEv.data)), { type: "heartbeat" });
    client.send(JSON.stringify({ type: "heartbeat" }));
    await hbDone;

    // Binary stream frame TX (server -> client)
    const streamPayload = Buffer.alloc(70000, 0x5a);
    const binMsgPromise = new Promise<MessageEvent>((resolve) => {
      client.addEventListener("message", (ev) => resolve(ev), { once: true });
    });
    serverConn.sendBinaryStream({ id: "bs_1", type: "stream", stream: { channel: "data", seq: 1, eof: true } }, streamPayload);
    const binEv = await binMsgPromise;
    assert.ok(binEv.data instanceof ArrayBuffer);
    assert.ok(Buffer.from(binEv.data).length > streamPayload.length);
    assert.equal(Buffer.from(binEv.data)[0], 0x02);

    salix.markExpectedClose();
    const clientClosed = new Promise<void>((resolve) => {
      client.addEventListener("close", () => resolve(), { once: true });
    });
    const serverClosed = new Promise<void>((resolve) => {
      serverConn.ws.once("close", () => resolve());
    });
    client.close(1000, "ok");
    await Promise.all([clientClosed, serverClosed]);
  } finally {
    await salix.close();
  }
});
