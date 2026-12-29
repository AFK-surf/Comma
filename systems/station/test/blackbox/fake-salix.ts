// Out-of-process Fake Salix HTTP + WebSocket server for black-box Station conformance testing.
// Supports text JSON frames and `0x02` binary stream frames in both directions.
// All waits are strictly event-driven (no real-time timers); unexpected child exits abort pending waits.
import { createServer, type IncomingMessage, type Server } from "node:http";
import type { AddressInfo } from "node:net";
import { Rfc6455Server, type Rfc6455Socket } from "./rfc6455.ts";
import {
  decodeBinaryFrame,
  encodeBinaryStreamFrame,
  extractStreamBytes,
  type WireMessage,
} from "./protocol.ts";

export type ExpectedAuth = {
  token: string;
  profile?: string;
  workload?: boolean;
  rejectWith401?: boolean;
};

export type HandshakeIdentity = {
  connector_run_id: string;
  device_id: string;
  connector_id: string;
  owner_user_id: string;
  connection_generation: number;
};

export type RejectedRequest = {
  status: number;
  reason: string;
  url: string;
  pathname: string;
};

export type RpcOutcome =
  | { ok: true; result: unknown; raw: WireMessage }
  | { ok: false; error: string; raw: WireMessage };

export type RecordedRpcSource = "wire" | "closed" | "transport";

export type RecordedRpc = {
  id: string;
  method: string;
  profile: string;
  ok: boolean;
  source: RecordedRpcSource;
  error?: string;
};

export type ReadStreamOutcome = {
  ok: boolean;
  result?: unknown;
  error?: string;
  bytes: Buffer;
  chunks: number;
  binaryChunks: number;
  eofSeen: boolean;
};

export type WriteStreamOutcome = {
  ok: boolean;
  readyReply: RpcOutcome;
  acks: number[];
  doneMessage?: WireMessage;
  doneSize?: number;
  error?: string;
};

export type TcpTunnelHandle = {
  id: string;
  connectedReply: Record<string, unknown>;
  sendData(data: Buffer, options?: { binary?: boolean }): Promise<void>;
  waitForData(minBytes: number): Promise<Buffer>;
  waitForPeerAck(minBytes: number): Promise<number>;
  close(): Promise<void>;
  getBinaryFramesReceived(): number;
  getPeerAckedBytes(): number;
  getProtocolErrors(): string[];
};

export type StationOutboundHandler = (
  method: string,
  params: Record<string, unknown>,
  msg: WireMessage,
) => Promise<unknown> | unknown;

type StreamCollector = {
  onFrame(msg: WireMessage, binaryBytes?: Buffer): void;
  onClose(reason: string): void;
};

function isPlainRecord(value: unknown): value is Record<string, unknown> {
  return Boolean(value) && typeof value === "object" && !Array.isArray(value);
}

export class FakeSalixConnection {
  readonly ws: Rfc6455Socket;
  readonly requestUrl: string;
  readonly headers: Record<string, string | string[] | undefined>;
  readonly identity: HandshakeIdentity;
  readonly profile: string;
  readonly metadataFrames: WireMessage[] = [];
  readonly outboundRequests: Array<{ method: string; params: Record<string, unknown> }> = [];
  readonly rpcLog: RecordedRpc[] = [];
  readonly protocolErrors: string[] = [];
  binaryFramesReceived = 0;
  binaryFramesSent = 0;
  textFramesReceived = 0;
  textFramesSent = 0;
  malformedFramesReceived = 0;

  private seq = 0;
  private closed = false;
  private expectedClose = false;
  private unexpectedCloseRecorded = false;
  private closeReason = "connection closed";
  private readonly pending = new Map<string, { method: string; resolve: (outcome: RpcOutcome) => void }>();
  private readonly streamCollectors = new Map<string, StreamCollector>();
  private heartbeatWaiters: Array<{ resolve: () => void; reject: (err: Error) => void }> = [];
  private metadataWaiters: Array<{ resolve: (m: WireMessage) => void; reject: (err: Error) => void }> = [];
  private outboundHandlers = new Map<string, StationOutboundHandler>();

  constructor(
    ws: Rfc6455Socket,
    req: IncomingMessage,
    identity: HandshakeIdentity,
    profile = "",
  ) {
    this.ws = ws;
    this.requestUrl = req.url ?? "/";
    this.headers = req.headers;
    this.identity = identity;
    this.profile = profile;

    ws.on("message", (raw, isBinary) => {
      if (isBinary) {
        const buf = Buffer.isBuffer(raw)
          ? raw
          : Array.isArray(raw)
            ? Buffer.concat(raw)
            : Buffer.from(raw);
        let decoded: ReturnType<typeof decodeBinaryFrame>;
        try {
          decoded = decodeBinaryFrame(buf);
        } catch (err) {
          this.malformedFramesReceived++;
          this.protocolErrors.push(
            `malformed binary frame: ${err instanceof Error ? err.message : String(err)}`,
          );
          return;
        }
        if (decoded.kind === "stream") {
          this.binaryFramesReceived++;
          this.handleIncomingStream(decoded.msg, decoded.bytes);
          return;
        }
        if (decoded.kind === "invalid_stream") {
          this.malformedFramesReceived++;
          this.protocolErrors.push(decoded.reason);
          if (decoded.id) {
            const pending = this.pending.get(decoded.id);
            if (pending) {
              this.pending.delete(decoded.id);
              this.rpcLog.push({
                id: decoded.id,
                method: pending.method,
                profile: this.profile,
                ok: false,
                source: "transport",
                error: decoded.reason,
              });
              pending.resolve({
                ok: false,
                error: decoded.reason,
                raw: { id: decoded.id, type: "error", error: decoded.reason },
              });
            }
            const collector = this.streamCollectors.get(decoded.id);
            if (collector) {
              this.streamCollectors.delete(decoded.id);
              collector.onClose(decoded.reason);
            }
          }
          return;
        }
        if (decoded.kind === "relay") {
          this.binaryFramesReceived++;
          return;
        }
        this.malformedFramesReceived++;
        this.protocolErrors.push(
          `unknown binary frame kind: 0x${decoded.kindByte < 0 ? "empty" : decoded.kindByte.toString(16)}`,
        );
        return;
      }

      const text = typeof raw === "string" ? raw : Buffer.from(raw as Buffer).toString("utf8");
      let parsed: unknown;
      try {
        parsed = JSON.parse(text);
      } catch (err) {
        this.malformedFramesReceived++;
        this.protocolErrors.push(
          `malformed JSON text frame: ${err instanceof Error ? err.message : String(err)}`,
        );
        return;
      }
      if (!isPlainRecord(parsed) || typeof parsed.type !== "string" || parsed.type.length === 0) {
        this.malformedFramesReceived++;
        this.protocolErrors.push("malformed JSON text frame: missing string 'type'");
        return;
      }
      this.textFramesReceived++;
      this.handleIncoming(parsed as WireMessage, undefined);
    });

    ws.on("error", () => {});

    ws.on("close", (code, reasonBuf) => {
      if (!this.expectedClose && !this.unexpectedCloseRecorded) {
        this.unexpectedCloseRecorded = true;
        const reasonText = reasonBuf && reasonBuf.length > 0 ? ` reason=${reasonBuf.toString("utf8")}` : "";
        this.protocolErrors.push(
          `${this.profile || "station"} connection closed unexpectedly (code=${code}${reasonText}; ${this.closeReason})`,
        );
      }
      this.failPending(this.closeReason);
    });
  }

  markExpectedClose(): void {
    this.expectedClose = true;
  }

  abort(reason: string): void {
    this.closeReason = reason;
    if (!this.expectedClose && !this.unexpectedCloseRecorded) {
      this.unexpectedCloseRecorded = true;
      this.protocolErrors.push(reason);
    }
    this.failPending(reason);
    try {
      this.ws.terminate();
    } catch {}
  }

  private failPending(reason: string): void {
    this.closed = true;
    for (const [id, entry] of this.pending) {
      this.rpcLog.push({
        id,
        method: entry.method,
        profile: this.profile,
        ok: false,
        source: "closed",
        error: reason,
      });
      entry.resolve({
        ok: false,
        error: reason,
        raw: { id, type: "error", error: reason },
      });
    }
    this.pending.clear();
    for (const waiter of this.metadataWaiters.splice(0)) {
      waiter.reject(new Error(`${reason} while waiting for metadata`));
    }
    for (const waiter of this.heartbeatWaiters.splice(0)) {
      waiter.reject(new Error(`${reason} while waiting for heartbeat`));
    }
    for (const collector of this.streamCollectors.values()) {
      collector.onClose(reason);
    }
    this.streamCollectors.clear();
  }

  setOutboundHandler(method: string, handler: StationOutboundHandler): void {
    this.outboundHandlers.set(method, handler);
  }

  sendJson(msg: WireMessage): void {
    if (this.closed) throw new Error("fake Salix socket is closed");
    this.textFramesSent++;
    this.ws.send(JSON.stringify(msg));
  }

  sendBinaryStream(msg: WireMessage, payload: Buffer): void {
    if (this.closed) throw new Error("fake Salix socket is closed");
    this.binaryFramesSent++;
    const frame = encodeBinaryStreamFrame(msg, payload);
    this.ws.send(frame, { binary: true });
  }

  sendConnected(): void {
    this.sendJson({
      type: "connected",
      connector_run_id: this.identity.connector_run_id,
      device_id: this.identity.device_id,
      connector_id: this.identity.connector_id,
      owner_user_id: this.identity.owner_user_id,
      connection_generation: this.identity.connection_generation,
      binary_streams: true,
      credential_renewal: true,
      relay_challenge: "0123456789abcdef0123456789abcdef",
    });
  }

  waitForMetadata(): Promise<WireMessage> {
    if (this.metadataFrames.length > 0) {
      return Promise.resolve(this.metadataFrames[0]!);
    }
    if (this.closed) {
      return Promise.reject(new Error(`${this.closeReason} before metadata frame`));
    }
    return new Promise((resolve, reject) => {
      this.metadataWaiters.push({ resolve, reject });
    });
  }

  heartbeat(): Promise<void> {
    if (this.closed) {
      return Promise.reject(new Error(`${this.closeReason} before heartbeat`));
    }
    return new Promise((resolve, reject) => {
      this.heartbeatWaiters.push({ resolve, reject });
      this.sendJson({ type: "heartbeat" });
    });
  }

  nextId(prefix = "bb"): string {
    return `${prefix}_${++this.seq}`;
  }

  call(
    method: string,
    params: Record<string, unknown> = {},
    options: { id?: string } = {},
  ): Promise<RpcOutcome> {
    const id = options.id ?? this.nextId("req");
    if (this.closed) {
      this.rpcLog.push({
        id,
        method,
        profile: this.profile,
        ok: false,
        source: "closed",
        error: this.closeReason,
      });
      return Promise.resolve({
        ok: false,
        error: this.closeReason,
        raw: { id, type: "error", error: this.closeReason },
      });
    }
    return new Promise((resolve) => {
      this.pending.set(id, { method, resolve });
      this.sendJson({ id, type: "request", method, params });
    });
  }

  /**
   * Calls a streaming read method (`read_stream`, `read_ref`, `meeting_artifact_read`),
   * automatically ACKing every incoming data chunk and collecting all streamed bytes.
   */
  async callReadStream(
    method: string,
    params: Record<string, unknown>,
  ): Promise<ReadStreamOutcome> {
    const id = this.nextId("rstream");
    const parts: Buffer[] = [];
    let chunks = 0;
    let binaryChunks = 0;
    let eofSeen = false;

    this.streamCollectors.set(id, {
      onFrame: (msg, binaryBytes) => {
        const stream = msg.stream;
        if (!stream || stream.channel !== "data") return;
        const chunk = extractStreamBytes(msg, binaryBytes);
        if (binaryBytes !== undefined) binaryChunks++;
        if (chunk.length > 0) {
          parts.push(chunk);
          chunks++;
        }
        if (stream.eof === true) {
          eofSeen = true;
        }
        if (typeof stream.seq === "number" && stream.seq > 0) {
          // ACK every sequenced data frame (required by read_stream, read_ref, meeting_artifact_read).
          this.sendJson({ id, type: "stream", stream: { channel: "ack", seq: stream.seq } });
        }
      },
      onClose: () => {},
    });

    try {
      const reply = await this.call(method, params, { id });
      if (!reply.ok) {
        return {
          ok: false,
          error: reply.error,
          bytes: Buffer.concat(parts),
          chunks,
          binaryChunks,
          eofSeen,
        };
      }
      return {
        ok: true,
        result: reply.result,
        bytes: Buffer.concat(parts),
        chunks,
        binaryChunks,
        eofSeen,
      };
    } finally {
      this.streamCollectors.delete(id);
    }
  }

  /**
   * Calls `write_stream`, validates `{ status: "ready" }`, streams chunks via `0x02` binary
   * frames (or JSON base64 frames), and strictly validates monotonic ACKs + final `done` frame
   * (`eof: true` and exact total `size`).
   */
  async callWriteStream(
    params: Record<string, unknown>,
    chunks: Buffer[],
    options: { binary?: boolean } = {},
  ): Promise<WriteStreamOutcome> {
    const id = this.nextId("wstream");
    const useBinary = options.binary ?? true;
    const list = chunks.length > 0 ? chunks : [Buffer.alloc(0)];
    const expectedTotalBytes = list.reduce((sum, buf) => sum + buf.length, 0);
    const acks: number[] = [];
    let lastAck = 0;
    const ackWaiters = new Map<number, { resolve: () => void; reject: (err: Error) => void }>();
    let doneResolve: ((msg: WireMessage) => void) | null = null;
    let doneReject: ((err: Error) => void) | null = null;
    let earlyDone: WireMessage | null = null;
    let earlyProtocolError: Error | null = null;

    const failStream = (err: Error) => {
      if (!earlyProtocolError) earlyProtocolError = err;
      for (const [, waiter] of ackWaiters) waiter.reject(err);
      ackWaiters.clear();
      if (doneReject) {
        const reject = doneReject;
        doneResolve = null;
        doneReject = null;
        reject(err);
      }
    };

    this.streamCollectors.set(id, {
      onFrame: (msg) => {
        const ch = msg.stream?.channel;
        if (ch === "ack") {
          const seq = msg.stream?.seq;
          if (typeof seq !== "number" || !Number.isSafeInteger(seq) || seq <= lastAck || seq > list.length) {
            const errMsg = `write_stream invalid ACK seq=${JSON.stringify(seq)} (last=${lastAck}, max=${list.length})`;
            this.protocolErrors.push(errMsg);
            failStream(new Error(errMsg));
            return;
          }
          lastAck = seq;
          acks.push(seq);
          const w = ackWaiters.get(seq);
          if (w) {
            ackWaiters.delete(seq);
            w.resolve();
          }
        } else if (ch === "done") {
          if (doneResolve) {
            const resolve = doneResolve;
            doneResolve = null;
            doneReject = null;
            resolve(msg);
          } else {
            earlyDone = msg;
          }
        } else {
          const errMsg = `write_stream unexpected stream channel=${JSON.stringify(ch)}`;
          this.protocolErrors.push(errMsg);
          failStream(new Error(errMsg));
        }
      },
      onClose: (reason) => {
        failStream(new Error(reason));
      },
    });

    try {
      const readyReply = await this.call("write_stream", params, { id });
      if (!readyReply.ok) {
        return { ok: false, readyReply, acks, error: readyReply.error };
      }
      const readyObj = isPlainRecord(readyReply.result) ? readyReply.result : null;
      if (!readyObj || readyObj.status !== "ready") {
        return {
          ok: false,
          readyReply,
          acks,
          error: `write_stream expected ready status "ready", got ${JSON.stringify(readyReply.result)}`,
        };
      }

      const waitAck = (seq: number) =>
        new Promise<void>((resolve, reject) => {
          if (earlyProtocolError) return reject(earlyProtocolError);
          if (acks.includes(seq)) return resolve();
          ackWaiters.set(seq, { resolve, reject });
        });

      const donePromise = new Promise<WireMessage>((resolve, reject) => {
        if (earlyProtocolError) return reject(earlyProtocolError);
        if (earlyDone) return resolve(earlyDone);
        doneResolve = resolve;
        doneReject = reject;
      });

      for (let i = 0; i < list.length; i++) {
        const seq = i + 1;
        const eof = i === list.length - 1;
        const chunk = list[i]!;
        if (useBinary) {
          this.sendBinaryStream(
            { id, type: "stream", stream: { channel: "data", seq, eof } },
            chunk,
          );
        } else {
          this.sendJson({
            id,
            type: "stream",
            stream: { channel: "data", seq, eof, data: chunk.toString("base64") },
          });
        }
        if (!eof) {
          await waitAck(seq);
        }
      }

      const doneMessage = await donePromise;
      if (doneMessage.error) {
        return { ok: false, readyReply, acks, doneMessage, error: doneMessage.error };
      }
      if (doneMessage.stream?.channel !== "done" || doneMessage.stream?.eof !== true) {
        return {
          ok: false,
          readyReply,
          acks,
          doneMessage,
          error: `write_stream done frame must have channel="done" and eof=true, got ${JSON.stringify(doneMessage.stream)}`,
        };
      }
      if (typeof doneMessage.stream.data !== "string" || doneMessage.stream.data.length === 0) {
        return {
          ok: false,
          readyReply,
          acks,
          doneMessage,
          error: `write_stream done frame missing JSON size payload: ${JSON.stringify(doneMessage.stream)}`,
        };
      }
      let donePayload: unknown;
      try {
        donePayload = JSON.parse(doneMessage.stream.data);
      } catch (err) {
        return {
          ok: false,
          readyReply,
          acks,
          doneMessage,
          error: `write_stream done frame data is not valid JSON: ${err instanceof Error ? err.message : String(err)}`,
        };
      }
      const doneSize = isPlainRecord(donePayload) ? donePayload.size : undefined;
      if (typeof doneSize !== "number" || !Number.isSafeInteger(doneSize) || doneSize !== expectedTotalBytes) {
        return {
          ok: false,
          readyReply,
          acks,
          doneMessage,
          error: `write_stream done size mismatch: got ${JSON.stringify(doneSize)}, expected ${expectedTotalBytes}`,
        };
      }
      return { ok: true, readyReply, acks, doneMessage, doneSize };
    } catch (error) {
      return {
        ok: false,
        readyReply: { ok: false, error: String(error), raw: { type: "error", error: String(error) } },
        acks,
        error: error instanceof Error ? error.message : String(error),
      };
    } finally {
      this.streamCollectors.delete(id);
    }
  }

  /**
   * Opens a `lan_tcp_dial` tunnel and returns a bidirectional handle over `tcp` / `tcp_ack`
   * stream frames, strictly validating monotonic cumulative `tcp_ack` sequence numbers.
   */
  async openTcpTunnel(
    params: Record<string, unknown>,
  ): Promise<{ ok: true; tunnel: TcpTunnelHandle } | { ok: false; error: string }> {
    const id = this.nextId("tcp");
    const received: Buffer[] = [];
    let totalReceived = 0;
    let bytesSent = 0;
    let peerAckedBytes = 0;
    let binaryCount = 0;
    let tunnelClosed = false;
    const tunnelProtocolErrors: string[] = [];
    const dataWaiters: Array<{ minBytes: number; check: () => void; fail: (err: Error) => void }> = [];
    const ackWaiters: Array<{ minBytes: number; check: () => void; fail: (err: Error) => void }> = [];

    const failAllWaiters = (err: Error) => {
      for (const w of dataWaiters.splice(0)) w.fail(err);
      for (const w of ackWaiters.splice(0)) w.fail(err);
    };

    const notifyDataWaiters = () => {
      for (let i = dataWaiters.length - 1; i >= 0; i--) {
        const w = dataWaiters[i]!;
        if (totalReceived >= w.minBytes) {
          dataWaiters.splice(i, 1);
          w.check();
        }
      }
    };

    const notifyAckWaiters = () => {
      for (let i = ackWaiters.length - 1; i >= 0; i--) {
        const w = ackWaiters[i]!;
        if (peerAckedBytes >= w.minBytes) {
          ackWaiters.splice(i, 1);
          w.check();
        }
      }
    };

    this.streamCollectors.set(id, {
      onFrame: (msg, binaryBytes) => {
        const ch = msg.stream?.channel;
        if (ch === "tcp") {
          if (binaryBytes !== undefined) binaryCount++;
          const chunk = extractStreamBytes(msg, binaryBytes);
          if (chunk.length > 0) {
            received.push(chunk);
            totalReceived += chunk.length;
            this.sendJson({ id, type: "stream", stream: { channel: "tcp_ack", seq: totalReceived } });
            notifyDataWaiters();
          }
          if (msg.stream?.eof === true || msg.error) {
            tunnelClosed = true;
            const reason = msg.error || "peer closed tunnel";
            failAllWaiters(new Error(`lan_tcp_dial ended (${reason})`));
          }
          return;
        }
        if (ch === "tcp_ack") {
          const seq = msg.stream?.seq;
          if (
            typeof seq !== "number" ||
            !Number.isSafeInteger(seq) ||
            seq <= peerAckedBytes ||
            seq > bytesSent
          ) {
            const errMsg = `lan_tcp_dial invalid tcp_ack seq=${JSON.stringify(seq)} (prev=${peerAckedBytes}, sent=${bytesSent})`;
            tunnelProtocolErrors.push(errMsg);
            this.protocolErrors.push(errMsg);
            failAllWaiters(new Error(errMsg));
            return;
          }
          peerAckedBytes = seq;
          notifyAckWaiters();
          return;
        }
        const errMsg = `lan_tcp_dial unexpected stream channel=${JSON.stringify(ch)}`;
        tunnelProtocolErrors.push(errMsg);
        this.protocolErrors.push(errMsg);
        failAllWaiters(new Error(errMsg));
      },
      onClose: (reason) => {
        tunnelClosed = true;
        failAllWaiters(
          new Error(
            `lan_tcp_dial closed (${reason}) (rx=${totalReceived}, peerAck=${peerAckedBytes})`,
          ),
        );
      },
    });

    const reply = await this.call("lan_tcp_dial", params, { id });
    if (!reply.ok) {
      this.streamCollectors.delete(id);
      return { ok: false, error: reply.error };
    }

    const tunnel: TcpTunnelHandle = {
      id,
      connectedReply: isPlainRecord(reply.result) ? reply.result : {},
      sendData: async (data, opts) => {
        bytesSent += data.length;
        if (opts?.binary ?? true) {
          this.sendBinaryStream({ id, type: "stream", stream: { channel: "tcp" } }, data);
        } else {
          this.sendJson({ id, type: "stream", stream: { channel: "tcp", data: data.toString("base64") } });
        }
      },
      waitForData: (minBytes) => {
        if (tunnelProtocolErrors.length > 0) {
          return Promise.reject(new Error(tunnelProtocolErrors[0]!));
        }
        if (totalReceived >= minBytes) {
          return Promise.resolve(Buffer.concat(received));
        }
        if (tunnelClosed) {
          return Promise.reject(
            new Error(`lan_tcp_dial closed before receiving ${minBytes} bytes (got ${totalReceived})`),
          );
        }
        return new Promise<Buffer>((resolve, reject) => {
          dataWaiters.push({
            minBytes,
            check: () => resolve(Buffer.concat(received)),
            fail: reject,
          });
        });
      },
      waitForPeerAck: (minBytes) => {
        if (tunnelProtocolErrors.length > 0) {
          return Promise.reject(new Error(tunnelProtocolErrors[0]!));
        }
        if (peerAckedBytes >= minBytes) {
          return Promise.resolve(peerAckedBytes);
        }
        if (tunnelClosed) {
          return Promise.reject(
            new Error(`lan_tcp_dial closed before tcp_ack reached ${minBytes} (got ${peerAckedBytes})`),
          );
        }
        return new Promise<number>((resolve, reject) => {
          ackWaiters.push({
            minBytes,
            check: () => resolve(peerAckedBytes),
            fail: reject,
          });
        });
      },
      close: async () => {
        tunnelClosed = true;
        if (!this.closed) {
          this.sendJson({ id, type: "stream", stream: { channel: "tcp", eof: true } });
        }
        this.streamCollectors.delete(id);
      },
      getBinaryFramesReceived: () => binaryCount,
      getPeerAckedBytes: () => peerAckedBytes,
      getProtocolErrors: () => [...tunnelProtocolErrors],
    };

    return { ok: true, tunnel };
  }

  private handleIncomingStream(msg: WireMessage, binaryBytes: Buffer): void {
    if (!msg.id) return;
    const collector = this.streamCollectors.get(msg.id);
    collector?.onFrame(msg, binaryBytes);
  }

  private handleIncoming(msg: WireMessage, binaryBytes?: Buffer): void {
    if (msg.type === "metadata") {
      this.metadataFrames.push(msg);
      for (const w of this.metadataWaiters.splice(0)) w.resolve(msg);
      return;
    }
    if (msg.type === "heartbeat") {
      for (const w of this.heartbeatWaiters.splice(0)) w.resolve();
      return;
    }
    if (msg.type === "response" || msg.type === "error") {
      const id = msg.id ?? "";
      const entry = this.pending.get(id);
      if (!entry) return;
      this.pending.delete(id);
      if (msg.type === "error") {
        const error = msg.error ?? "unknown error";
        this.rpcLog.push({ id, method: entry.method, profile: this.profile, ok: false, source: "wire", error });
        entry.resolve({ ok: false, error, raw: msg });
      } else {
        this.rpcLog.push({ id, method: entry.method, profile: this.profile, ok: true, source: "wire" });
        entry.resolve({ ok: true, result: msg.result, raw: msg });
      }
      return;
    }
    if (msg.type === "stream" && msg.id) {
      const collector = this.streamCollectors.get(msg.id);
      collector?.onFrame(msg, binaryBytes);
      return;
    }
    if (msg.type === "request" && msg.id && msg.method) {
      void this.handleStationOutboundRequest(msg);
    }
  }

  private async handleStationOutboundRequest(msg: WireMessage): Promise<void> {
    const id = msg.id!;
    const method = msg.method!;
    const params = (msg.params ?? {}) as Record<string, unknown>;
    this.outboundRequests.push({ method, params });

    try {
      const custom = this.outboundHandlers.get(method);
      if (custom) {
        const result = await custom(method, params, msg);
        if (!this.closed) this.sendJson({ id, type: "response", result });
        return;
      }

      // Default responses for Station background housekeeping RPCs so slots never block.
      if (method === "relay_register") {
        this.sendJson({ id, type: "response", result: { registered: true } });
        return;
      }
      if (method === "task.index" || method === "stats.index") {
        const epoch = typeof params.epoch === "string" ? params.epoch : "";
        const through = typeof params.through === "number" ? params.through : 0;
        this.sendJson({ id, type: "response", result: { epoch, through } });
        return;
      }
      if (method === "meeting_runtime_capabilities") {
        this.sendJson({ id, type: "response", result: { artifact_transport_versions: ["opaque-v1"] } });
        return;
      }
      if (method === "meeting_runtime_event") {
        this.sendJson({ id, type: "response", result: { accepted: true } });
        return;
      }
      this.sendJson({ id, type: "response", result: { ok: true } });
    } catch (error) {
      if (!this.closed) {
        this.sendJson({
          id,
          type: "error",
          error: error instanceof Error ? error.message : String(error),
        });
      }
    }
  }
}

export class FakeSalixServer {
  private readonly httpServer: Server;
  private readonly wss: Rfc6455Server;
  private readonly auth: ExpectedAuth;
  private generation = 0;
  private abortedReason: string | null = null;
  readonly rejectedRequests: RejectedRequest[] = [];
  readonly connections: FakeSalixConnection[] = [];
  readonly unexpectedAborts: string[] = [];
  private connectionWaiters: Array<{ resolve: (conn: FakeSalixConnection) => void; reject: (err: Error) => void }> = [];
  private rejectionWaiters: Array<{ resolve: (entry: RejectedRequest) => void; reject: (err: Error) => void }> = [];
  private port = 0;

  constructor(auth: ExpectedAuth) {
    this.auth = auth;
    this.httpServer = createServer((_req, res) => {
      res.writeHead(404).end("not found");
    });
    this.wss = new Rfc6455Server();

    this.httpServer.on("upgrade", (req, socket, head) => {
      socket.on("error", () => {});
      const url = new URL(req.url ?? "/", "http://127.0.0.1");
      if (url.pathname !== "/v1/connect") {
        this.recordRejection({
          status: 404,
          reason: "wrong path",
          url: req.url ?? "",
          pathname: url.pathname,
        });
        socket.write("HTTP/1.1 404 Not Found\r\nConnection: close\r\n\r\n");
        socket.destroy();
        return;
      }
      const authHeader = String(req.headers.authorization ?? "");
      const expected = `Bearer ${this.auth.token}`;
      const workloadHeader = String(req.headers["x-salix-credential-kind"] ?? "");
      if (
        this.auth.rejectWith401 ||
        authHeader !== expected ||
        (this.auth.workload === true && workloadHeader !== "workload")
      ) {
        this.recordRejection({
          status: 401,
          reason: this.auth.rejectWith401 ? "forced 401" : "credential mismatch",
          url: req.url ?? "",
          pathname: url.pathname,
        });
        socket.write("HTTP/1.1 401 Unauthorized\r\nConnection: close\r\n\r\n");
        socket.destroy();
        return;
      }

      this.wss.handleUpgrade(req, socket, head, (ws) => {
        this.generation++;
        const identity: HandshakeIdentity = {
          connector_run_id: `run_bb_${this.generation}`,
          device_id: `dev_bb_${this.generation}`,
          connector_id: `conn_bb_${this.generation}`,
          owner_user_id: "usr_blackbox_lin",
          connection_generation: this.generation,
        };
        const conn = new FakeSalixConnection(ws, req, identity, this.auth.profile ?? "");
        this.connections.push(conn);
        conn.sendConnected();
        for (const w of this.connectionWaiters.splice(0)) w.resolve(conn);
      });
    });
  }

  private recordRejection(entry: RejectedRequest): void {
    this.rejectedRequests.push(entry);
    for (const w of this.rejectionWaiters.splice(0)) w.resolve(entry);
  }

  markExpectedClose(): void {
    for (const conn of this.connections) conn.markExpectedClose();
  }

  abort(reason: string): void {
    if (!this.abortedReason) this.abortedReason = reason;
    this.unexpectedAborts.push(reason);
    const err = new Error(reason);
    for (const w of this.connectionWaiters.splice(0)) w.reject(err);
    for (const w of this.rejectionWaiters.splice(0)) w.reject(err);
    for (const conn of this.connections) conn.abort(reason);
  }

  async start(): Promise<string> {
    await new Promise<void>((resolve, reject) => {
      this.httpServer.once("error", reject);
      this.httpServer.listen(0, "127.0.0.1", () => {
        this.httpServer.off("error", reject);
        this.port = (this.httpServer.address() as AddressInfo).port;
        resolve();
      });
    });
    return `http://127.0.0.1:${this.port}`;
  }

  waitForConnection(): Promise<FakeSalixConnection> {
    if (this.connections.length > 0) {
      return Promise.resolve(this.connections[this.connections.length - 1]!);
    }
    if (this.abortedReason) {
      return Promise.reject(new Error(this.abortedReason));
    }
    return new Promise((resolve, reject) => {
      this.connectionWaiters.push({ resolve, reject });
    });
  }

  waitForRejection(): Promise<RejectedRequest> {
    if (this.rejectedRequests.length > 0) {
      return Promise.resolve(this.rejectedRequests[0]!);
    }
    if (this.abortedReason) {
      return Promise.reject(new Error(this.abortedReason));
    }
    return new Promise((resolve, reject) => {
      this.rejectionWaiters.push({ resolve, reject });
    });
  }

  async close(): Promise<void> {
    this.markExpectedClose();
    for (const conn of this.connections) {
      try {
        conn.ws.terminate();
      } catch {}
    }
    await new Promise<void>((resolve) => this.wss.close(() => resolve()));
    await new Promise<void>((resolve) => this.httpServer.close(() => resolve()));
  }
}
