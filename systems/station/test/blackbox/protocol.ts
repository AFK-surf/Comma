// Standalone wire-protocol codec for the Station black-box harness.
// Intentionally imports ZERO code from systems/station/src/** so it acts as an
// independent conformance oracle for both Node Station and future Pion Station binaries.

export const RELAY_FRAME_KIND = 0x01;
export const STREAM_FRAME_KIND = 0x02;

export type WireStream = {
  channel?: string;
  data?: string;
  eof?: boolean;
  seq?: number;
};

export type WireMessage = {
  id?: string;
  type: string;
  method?: string;
  params?: Record<string, unknown>;
  result?: unknown;
  error?: string;
  stream?: WireStream;
  capabilities?: Record<string, unknown>;
  skills?: unknown[];
  system_info?: Record<string, unknown>;
  connector_health?: Record<string, unknown>;
  connector_run_id?: string;
  device_id?: string;
  connector_id?: string;
  owner_user_id?: string;
  connection_generation?: number;
  binary_streams?: boolean;
  credential_renewal?: boolean;
  relay_challenge?: string;
  [key: string]: unknown;
};

export type DecodedBinaryFrame =
  | { kind: "stream"; msg: WireMessage; bytes: Buffer }
  | { kind: "invalid_stream"; reason: string; id?: string }
  | { kind: "relay"; peerHex: string; payload: Buffer }
  | { kind: "unknown"; kindByte: number; raw: Buffer };

function isPlainObject(value: unknown): value is Record<string, unknown> {
  return Boolean(value) && typeof value === "object" && !Array.isArray(value);
}

/** Encodes a `0x02` binary stream frame: [0x02][u32 BE jsonLen][JSON header][raw bytes]. */
export function encodeBinaryStreamFrame(msg: WireMessage, payload: Buffer): Buffer {
  const headerObj: WireMessage = {
    ...msg,
    stream: msg.stream
      ? {
          ...(msg.stream.channel !== undefined ? { channel: msg.stream.channel } : {}),
          ...(msg.stream.eof !== undefined ? { eof: msg.stream.eof } : {}),
          ...(msg.stream.seq !== undefined ? { seq: msg.stream.seq } : {}),
        }
      : undefined,
  };
  const headerBytes = Buffer.from(JSON.stringify(headerObj), "utf8");
  const prefix = Buffer.alloc(5);
  prefix[0] = STREAM_FRAME_KIND;
  prefix.writeUInt32BE(headerBytes.length, 1);
  return Buffer.concat([prefix, headerBytes, payload]);
}

/** Decodes an incoming WebSocket binary frame from Station. */
export function decodeBinaryFrame(buf: Buffer): DecodedBinaryFrame {
  if (buf.length === 0) {
    return { kind: "unknown", kindByte: -1, raw: buf };
  }
  const kindByte = buf[0]!;
  if (kindByte === STREAM_FRAME_KIND) {
    if (buf.length < 5) {
      throw new Error(`truncated 0x02 stream frame (${buf.length} bytes)`);
    }
    const headerLen = buf.readUInt32BE(1);
    if (5 + headerLen > buf.length) {
      throw new Error(`invalid 0x02 header length ${headerLen} for frame of ${buf.length} bytes`);
    }
    const headerJson = buf.subarray(5, 5 + headerLen).toString("utf8");
    const parsed: unknown = JSON.parse(headerJson);
    if (!isPlainObject(parsed)) {
      return { kind: "invalid_stream", reason: "invalid 0x02 stream frame: header must be a JSON object" };
    }
    const id = typeof parsed.id === "string" && parsed.id.length > 0 ? parsed.id : undefined;
    if (typeof parsed.type !== "string" || parsed.type.length === 0) {
      return {
        kind: "invalid_stream",
        reason: "invalid 0x02 stream frame: missing string 'type'",
        ...(id ? { id } : {}),
      };
    }
    if (!isPlainObject(parsed.stream)) {
      return {
        kind: "invalid_stream",
        reason: `invalid 0x02 stream frame: missing object 'stream' (type=${JSON.stringify(parsed.type)})`,
        ...(id ? { id } : {}),
      };
    }
    if (parsed.type !== "stream") {
      return {
        kind: "invalid_stream",
        reason: `invalid 0x02 stream frame: non-stream type=${JSON.stringify(parsed.type)} is forbidden in binary stream frame`,
        ...(id ? { id } : {}),
      };
    }
    if (typeof parsed.stream.channel !== "string" || parsed.stream.channel.length === 0) {
      return {
        kind: "invalid_stream",
        reason: "invalid 0x02 stream frame: missing non-empty string 'stream.channel'",
        ...(id ? { id } : {}),
      };
    }
    const msg = parsed as WireMessage;
    const bytes = Buffer.from(buf.subarray(5 + headerLen));
    return { kind: "stream", msg, bytes };
  }
  if (kindByte === RELAY_FRAME_KIND) {
    if (buf.length < 33) {
      throw new Error(`truncated 0x01 relay frame (${buf.length} bytes)`);
    }
    return {
      kind: "relay",
      peerHex: buf.subarray(1, 33).toString("hex"),
      payload: Buffer.from(buf.subarray(33)),
    };
  }
  return { kind: "unknown", kindByte, raw: buf };
}

/** Extracts raw payload bytes from either a decoded binary stream frame or a JSON base64 stream frame. */
export function extractStreamBytes(msg: WireMessage, binaryBytes?: Buffer): Buffer {
  if (binaryBytes !== undefined) return binaryBytes;
  const data = msg.stream?.data;
  if (typeof data !== "string" || data.length === 0) return Buffer.alloc(0);
  return Buffer.from(data, "base64");
}
