// Zero-dependency RFC 6455 WebSocket server for out-of-process black-box conformance tests.
// Strictly event-driven using Node built-ins only (no timers, clocks, or external packages).
import { createHash } from "node:crypto";
import { EventEmitter } from "node:events";
import type { IncomingMessage } from "node:http";
import type { Duplex } from "node:stream";

const WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
const DEFAULT_MAX_PAYLOAD_BYTES = 64 * 1024 * 1024;
const UTF8_DECODER = new TextDecoder("utf-8", { fatal: true });

const OP_CONT = 0x0;
const OP_TEXT = 0x1;
const OP_BINARY = 0x2;
const OP_CLOSE = 0x8;
const OP_PING = 0x9;
const OP_PONG = 0xa;

export type Rfc6455Options = {
  maxPayloadBytes?: number;
};

export type Rfc6455SendOptions = {
  binary?: boolean;
};

function isValidWireCloseCode(code: number): boolean {
  if (code >= 1000 && code <= 1014) {
    return code !== 1004 && code !== 1005 && code !== 1006;
  }
  return code >= 3000 && code <= 4999;
}

function encodeServerFrameHeader(opcode: number, payloadLength: number): Buffer {
  if (payloadLength < 126) {
    const header = Buffer.allocUnsafe(2);
    header[0] = 0x80 | (opcode & 0x0f);
    header[1] = payloadLength;
    return header;
  }
  if (payloadLength <= 0xffff) {
    const header = Buffer.allocUnsafe(4);
    header[0] = 0x80 | (opcode & 0x0f);
    header[1] = 126;
    header.writeUInt16BE(payloadLength, 2);
    return header;
  }
  const header = Buffer.allocUnsafe(10);
  header[0] = 0x80 | (opcode & 0x0f);
  header[1] = 127;
  header.writeBigUInt64BE(BigInt(payloadLength), 2);
  return header;
}

function decodeUtf8Strict(buf: Buffer): boolean {
  try {
    UTF8_DECODER.decode(buf);
    return true;
  } catch {
    return false;
  }
}

function writeHttpRejection(socket: Duplex, statusLine: string, extraHeaders = ""): void {
  if (socket.destroyed || !socket.writable) return;
  socket.write(`HTTP/1.1 ${statusLine}\r\n${extraHeaders}Connection: close\r\n\r\n`);
  socket.destroy();
}

export class Rfc6455Socket extends EventEmitter {
  private readonly socket: Duplex;
  private readonly maxPayloadBytes: number;
  private chunks: Buffer[] = [];
  private offset = 0;
  private buffered = 0;
  private fragmentOpcode: number | null = null;
  private fragmentChunks: Buffer[] = [];
  private fragmentBytes = 0;
  private closeFrameSent = false;
  private closeFrameReceived = false;
  private closed = false;
  private started = false;

  private readonly onData = (chunk: Buffer | string): void => {
    const buf = typeof chunk === "string" ? Buffer.from(chunk, "utf8") : chunk;
    if (buf.length === 0) return;
    this.chunks.push(buf);
    this.buffered += buf.length;
    this.drainFrames();
  };

  private readonly onError = (err: Error): void => {
    if (!this.closed && this.listenerCount("error") > 0) {
      this.emit("error", err);
    }
  };

  private readonly onSocketEnd = (): void => {
    // Node's HTTP server creates upgraded sockets with allowHalfOpen: true, so a
    // peer TCP FIN/destroy without a WebSocket Close frame emits "end" while the
    // server's writable half stays open until we close it.
    if (!this.socket.destroyed) {
      this.socket.destroy();
    }
    this.finishClose(1006, Buffer.alloc(0));
  };

  private readonly onSocketClose = (): void => {
    this.finishClose(1006, Buffer.alloc(0));
  };

  constructor(socket: Duplex, options: Rfc6455Options = {}) {
    super();
    this.socket = socket;
    const max = options.maxPayloadBytes ?? DEFAULT_MAX_PAYLOAD_BYTES;
    if (!Number.isSafeInteger(max) || max < 0) {
      throw new RangeError(`maxPayloadBytes must be a non-negative safe integer (got ${max})`);
    }
    this.maxPayloadBytes = max;

    this.socket.on("error", this.onError);
    this.socket.on("end", this.onSocketEnd);
    this.socket.on("close", this.onSocketClose);
  }

  override on(event: "message", listener: (data: Buffer, isBinary: boolean) => void): this;
  override on(event: "close", listener: (code: number, reason: Buffer) => void): this;
  override on(event: "error", listener: (err: Error) => void): this;
  override on(event: string | symbol, listener: (...args: any[]) => void): this;
  override on(event: string | symbol, listener: (...args: any[]) => void): this {
    return super.on(event, listener);
  }

  override once(event: "message", listener: (data: Buffer, isBinary: boolean) => void): this;
  override once(event: "close", listener: (code: number, reason: Buffer) => void): this;
  override once(event: "error", listener: (err: Error) => void): this;
  override once(event: string | symbol, listener: (...args: any[]) => void): this;
  override once(event: string | symbol, listener: (...args: any[]) => void): this {
    return super.once(event, listener);
  }

  /** Attaches socket data listener and processes any pipelined upgrade head bytes. */
  start(head?: Buffer): void {
    if (this.started || this.closed) return;
    this.started = true;
    this.socket.on("data", this.onData);
    if (head && head.length > 0) {
      this.onData(head);
    }
  }

  send(data: string | Buffer | Uint8Array, options?: Rfc6455SendOptions): void {
    if (this.closed || this.closeFrameSent || this.socket.destroyed) return;
    const isBinary = options?.binary ?? typeof data !== "string";
    const payload =
      typeof data === "string"
        ? Buffer.from(data, "utf8")
        : Buffer.isBuffer(data)
          ? data
          : Buffer.from(data.buffer, data.byteOffset, data.byteLength);
    this.writeFrame(isBinary ? OP_BINARY : OP_TEXT, payload);
  }

  close(code = 1000, reason = ""): void {
    if (this.closed || this.closeFrameSent) return;
    if (!isValidWireCloseCode(code)) {
      throw new RangeError(`invalid RFC 6455 close code: ${code}`);
    }
    const reasonBuf = Buffer.from(reason, "utf8");
    if (reasonBuf.length > 123) {
      throw new RangeError(`RFC 6455 close reason exceeds 123 bytes (got ${reasonBuf.length})`);
    }
    const payload = Buffer.allocUnsafe(2 + reasonBuf.length);
    payload.writeUInt16BE(code, 0);
    reasonBuf.copy(payload, 2);
    this.closeFrameSent = true;
    this.writeFrame(OP_CLOSE, payload);
    this.socket.end();
  }

  terminate(): void {
    if (!this.socket.destroyed) {
      this.socket.destroy();
    }
    this.finishClose(1006, Buffer.alloc(0));
  }

  private writeFrame(opcode: number, payload: Buffer): void {
    if (this.socket.destroyed || !this.socket.writable) return;
    const header = encodeServerFrameHeader(opcode, payload.length);
    if (payload.length === 0) {
      this.socket.write(header);
      return;
    }
    const corkable = this.socket as Duplex & { cork?: () => void; uncork?: () => void };
    if (typeof corkable.cork === "function" && typeof corkable.uncork === "function") {
      corkable.cork();
      this.socket.write(header);
      this.socket.write(payload);
      corkable.uncork();
    } else {
      this.socket.write(Buffer.concat([header, payload]));
    }
  }

  private finishClose(code: number, reason: Buffer): void {
    if (this.closed) return;
    this.closed = true;
    this.socket.off("data", this.onData);
    this.socket.off("error", this.onError);
    this.socket.off("end", this.onSocketEnd);
    this.socket.off("close", this.onSocketClose);
    this.chunks = [];
    this.offset = 0;
    this.buffered = 0;
    this.fragmentOpcode = null;
    this.fragmentChunks = [];
    this.fragmentBytes = 0;
    this.emit("close", code, reason);
  }

  private failProtocol(code: number, reason: string): void {
    const reasonBuf = Buffer.from(reason, "utf8");
    const safeReason = reasonBuf.length > 123 ? reasonBuf.subarray(0, 123) : reasonBuf;
    const payload = Buffer.allocUnsafe(2 + safeReason.length);
    payload.writeUInt16BE(code, 0);
    safeReason.copy(payload, 2);
    this.closeFrameReceived = true;
    if (!this.closeFrameSent) {
      this.closeFrameSent = true;
      this.writeFrame(OP_CLOSE, payload);
      this.socket.end();
    }
    this.finishClose(code, safeReason);
  }

  private peek(length: number): Buffer {
    const first = this.chunks[0]!;
    if (first.length - this.offset >= length) {
      return first.subarray(this.offset, this.offset + length);
    }
    const mergedParts: Buffer[] = [];
    for (let i = 0; i < this.chunks.length; i++) {
      const part = this.chunks[i]!;
      mergedParts.push(i === 0 && this.offset > 0 ? part.subarray(this.offset) : part);
    }
    const merged = Buffer.concat(mergedParts, this.buffered);
    this.chunks = [merged];
    this.offset = 0;
    return merged.subarray(0, length);
  }

  private consume(length: number): void {
    this.buffered -= length;
    let remaining = length;
    while (remaining > 0) {
      const first = this.chunks[0]!;
      const available = first.length - this.offset;
      if (remaining < available) {
        this.offset += remaining;
        return;
      }
      remaining -= available;
      this.chunks.shift();
      this.offset = 0;
    }
  }

  private drainFrames(): void {
    while (!this.closed && !this.closeFrameReceived) {
      if (this.buffered < 2) return;
      const prefix = this.peek(2);
      const b0 = prefix[0]!;
      const b1 = prefix[1]!;
      const fin = (b0 & 0x80) !== 0;
      const rsv = b0 & 0x70;
      const opcode = b0 & 0x0f;
      const masked = (b1 & 0x80) !== 0;
      const len7 = b1 & 0x7f;

      if (rsv !== 0) {
        this.failProtocol(1002, "unexpected RSV bits");
        return;
      }
      // RFC 6455 §5.1: clients MUST mask all frames sent to the server.
      if (!masked) {
        this.failProtocol(1002, "client frame must be masked");
        return;
      }

      const isControl = opcode >= 0x8;
      if (isControl && (!fin || len7 >= 126)) {
        this.failProtocol(1002, "invalid control frame");
        return;
      }

      let headerLen = 2;
      let payloadLen = 0;
      if (len7 === 126) {
        headerLen = 4;
        if (this.buffered < headerLen + 4) return;
        const hdr = this.peek(headerLen);
        payloadLen = hdr.readUInt16BE(2);
      } else if (len7 === 127) {
        headerLen = 10;
        if (this.buffered < headerLen + 4) return;
        const hdr = this.peek(headerLen);
        const bigLen = hdr.readBigUInt64BE(2);
        if ((bigLen >> 63n) !== 0n) {
          this.failProtocol(1002, "invalid 64-bit payload length");
          return;
        }
        if (bigLen > BigInt(this.maxPayloadBytes)) {
          this.failProtocol(1009, "payload exceeds maximum size");
          return;
        }
        payloadLen = Number(bigLen);
      } else {
        payloadLen = len7;
      }

      if (payloadLen > this.maxPayloadBytes) {
        this.failProtocol(1009, "payload exceeds maximum size");
        return;
      }

      const maskOffset = headerLen;
      headerLen += 4;
      const totalLen = headerLen + payloadLen;
      if (this.buffered < totalLen) return;

      const rawFrame = this.peek(totalLen);
      const mask = rawFrame.subarray(maskOffset, headerLen);
      const payload = Buffer.allocUnsafe(payloadLen);
      for (let i = 0; i < payloadLen; i++) {
        payload[i] = rawFrame[headerLen + i]! ^ mask[i & 3]!;
      }
      this.consume(totalLen);

      this.handleFrame(fin, opcode, payload);
    }
  }

  private handleFrame(fin: boolean, opcode: number, payload: Buffer): void {
    switch (opcode) {
      case OP_PING: {
        if (!this.closeFrameSent && !this.socket.destroyed) {
          this.writeFrame(OP_PONG, payload);
        }
        return;
      }
      case OP_PONG: {
        return;
      }
      case OP_CLOSE: {
        this.closeFrameReceived = true;
        if (payload.length === 1) {
          this.failProtocol(1002, "invalid close frame length");
          return;
        }
        let code = 1005;
        let reason: Buffer = Buffer.alloc(0);
        let echoPayload: Buffer = Buffer.alloc(0);
        if (payload.length >= 2) {
          code = payload.readUInt16BE(0);
          reason = payload.subarray(2);
          if (!isValidWireCloseCode(code)) {
            this.failProtocol(1002, "invalid close code");
            return;
          }
          if (reason.length > 0 && !decodeUtf8Strict(reason)) {
            this.failProtocol(1007, "invalid close reason utf-8");
            return;
          }
          echoPayload = payload;
        }
        if (!this.closeFrameSent) {
          this.closeFrameSent = true;
          this.writeFrame(OP_CLOSE, echoPayload);
          this.socket.end();
        }
        this.finishClose(code, reason);
        return;
      }
      case OP_TEXT:
      case OP_BINARY: {
        if (this.fragmentOpcode !== null) {
          this.failProtocol(1002, "unexpected data frame during fragmentation");
          return;
        }
        if (fin) {
          if (opcode === OP_TEXT && !decodeUtf8Strict(payload)) {
            this.failProtocol(1007, "invalid utf-8 text frame");
            return;
          }
          this.emit("message", payload, opcode === OP_BINARY);
          return;
        }
        if (payload.length > this.maxPayloadBytes) {
          this.failProtocol(1009, "fragmented message exceeds maximum size");
          return;
        }
        this.fragmentOpcode = opcode;
        this.fragmentChunks = [payload];
        this.fragmentBytes = payload.length;
        return;
      }
      case OP_CONT: {
        if (this.fragmentOpcode === null) {
          this.failProtocol(1002, "unexpected continuation frame");
          return;
        }
        if (this.fragmentBytes + payload.length > this.maxPayloadBytes) {
          this.failProtocol(1009, "fragmented message exceeds maximum size");
          return;
        }
        this.fragmentChunks.push(payload);
        this.fragmentBytes += payload.length;
        if (!fin) return;

        const isBinary = this.fragmentOpcode === OP_BINARY;
        const assembled =
          this.fragmentChunks.length === 1
            ? this.fragmentChunks[0]!
            : Buffer.concat(this.fragmentChunks, this.fragmentBytes);
        this.fragmentOpcode = null;
        this.fragmentChunks = [];
        this.fragmentBytes = 0;

        if (!isBinary && !decodeUtf8Strict(assembled)) {
          this.failProtocol(1007, "invalid utf-8 text message");
          return;
        }
        this.emit("message", assembled, isBinary);
        return;
      }
      default: {
        this.failProtocol(1002, `unsupported opcode 0x${opcode.toString(16)}`);
      }
    }
  }
}

export class Rfc6455Server {
  private readonly maxPayloadBytes: number;
  private readonly clients = new Set<Rfc6455Socket>();

  constructor(options: Rfc6455Options = {}) {
    this.maxPayloadBytes = options.maxPayloadBytes ?? DEFAULT_MAX_PAYLOAD_BYTES;
  }

  handleUpgrade(
    req: IncomingMessage,
    socket: Duplex,
    head: Buffer,
    cb: (ws: Rfc6455Socket) => void,
  ): void {
    if (req.method !== undefined && req.method !== "GET") {
      writeHttpRejection(socket, "405 Method Not Allowed");
      return;
    }

    const rawUpgrade = req.headers.upgrade;
    const upgrade = typeof rawUpgrade === "string" ? rawUpgrade.trim().toLowerCase() : "";
    if (upgrade !== "websocket") {
      writeHttpRejection(socket, "400 Bad Request");
      return;
    }

    const rawConnection = req.headers.connection;
    const connectionValue = Array.isArray(rawConnection) ? rawConnection.join(",") : (rawConnection ?? "");
    const hasUpgradeToken = connectionValue
      .split(",")
      .some((part) => part.trim().toLowerCase() === "upgrade");
    if (!hasUpgradeToken) {
      writeHttpRejection(socket, "400 Bad Request");
      return;
    }

    const rawVersion = req.headers["sec-websocket-version"];
    if (rawVersion !== undefined && rawVersion !== "13") {
      writeHttpRejection(socket, "426 Upgrade Required", "Sec-WebSocket-Version: 13\r\n");
      return;
    }

    const rawKey = req.headers["sec-websocket-key"];
    const key = typeof rawKey === "string" ? rawKey.trim() : "";
    if (key.length === 0) {
      writeHttpRejection(socket, "400 Bad Request");
      return;
    }

    const accept = createHash("sha1").update(key + WS_GUID).digest("base64");
    const tcpSocket = socket as Duplex & { setNoDelay?: (noDelay?: boolean) => void };
    if (typeof tcpSocket.setNoDelay === "function") {
      tcpSocket.setNoDelay(true);
    }

    socket.write(
      `HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ${accept}\r\n\r\n`,
    );

    const ws = new Rfc6455Socket(socket, { maxPayloadBytes: this.maxPayloadBytes });
    this.clients.add(ws);
    ws.once("close", () => {
      this.clients.delete(ws);
    });
    cb(ws);
    ws.start(head);
  }

  close(cb?: () => void): void {
    const active = [...this.clients];
    this.clients.clear();
    for (const client of active) {
      try {
        client.terminate();
      } catch {}
    }
    cb?.();
  }
}
