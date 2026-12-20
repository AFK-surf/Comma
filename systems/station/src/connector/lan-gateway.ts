// HTTP requests (http_request, and lan_http_request from a gateway device with tighter limits) and UDP request/reply
// (udp_request): bounded in bytes, time and responses, never following redirects.
import { type IncomingMessage, request as nodeHttpRequest } from "node:http";
import { request as httpsRequest } from "node:https";
import { createSocket } from "node:dgram";
import { lookup } from "node:dns/promises";
import { isIP } from "node:net";
import { Duration, Effect } from "effect";
import { lanScriptCapability } from "./lan-script.ts";
import { defaultString, intParam, mapParam, stringFromAny, stringParam } from "./message.ts";

export const LAN_GATEWAY_MAX_BYTES = 64 * 1024;
export const LAN_GATEWAY_MAX_TIMEOUT_SECONDS = 30;
export const LAN_GATEWAY_DEFAULT_TIMEOUT = Duration.seconds(10);
export const LAN_UDP_MAX_PAYLOAD_BYTES = 1472;
export const LAN_UDP_MAX_RESPONSES = 16;
export const LAN_UDP_MAX_RESPONSE_BYTES = 64 * 1024;
export const LAN_UDP_DEFAULT_TIMEOUT_MS = 2_000;
export const LAN_UDP_MAX_TIMEOUT_MS = 10_000;
export const HTTP_REQUEST_MAX_BYTES = 10 * 1024 * 1024;

export function lanGatewayCapability() {
  return {
    methods: ["lan_http_request", "lan_tcp_dial", "udp_request", "lan_script"],
    max_bytes: LAN_GATEWAY_MAX_BYTES,
    max_timeout_seconds: LAN_GATEWAY_MAX_TIMEOUT_SECONDS,
    script: lanScriptCapability(),
  };
}

export type HttpLimits = { defaultTimeout: Duration.Duration; maxTimeout?: Duration.Duration; maxBytes: number; lanOnly?: boolean };

const toError = (e: unknown) => (e instanceof Error ? e : new Error(String(e)));

/** Dotted-quad bytes, or null when `address` is not one. */
const ipv4Bytes = (address: string): number[] | null => {
  const parts = address.split(".");
  if (parts.length !== 4) return null;
  const bytes: number[] = [];
  for (const part of parts) {
    if (!/^\d{1,3}$/.test(part)) return null;
    const value = Number(part);
    if (value > 255) return null;
    bytes.push(value);
  }
  return bytes;
};

const HEXTET = /^[0-9a-f]{1,4}$/;

/** The 8 hextets of an IPv6 address (an embedded IPv4 tail allowed), or null. */
const ipv6Groups = (raw: string): number[] | null => {
  let text = raw;
  const lastColon = raw.lastIndexOf(":");
  if (lastColon >= 0) {
    const tail = ipv4Bytes(raw.slice(lastColon + 1));
    if (tail) {
      // ::ffff:1.2.3.4 becomes two hextets, parsed like any other.
      text = raw.slice(0, lastColon + 1) + ((tail[0] << 8) | tail[1]).toString(16) + ":" + ((tail[2] << 8) | tail[3]).toString(16);
    }
  }
  const halves = text.split("::");
  if (halves.length > 2) return null;
  const parse = (part: string): number[] | null => {
    if (part === "") return [];
    const groups = part.split(":");
    if (!groups.every((group) => HEXTET.test(group))) return null;
    return groups.map((group) => Number.parseInt(group, 16));
  };
  const left = parse(halves[0]);
  const right = halves.length === 2 ? parse(halves[1]) : [];
  if (left === null || right === null) return null;
  const fill = 8 - left.length - right.length;
  if (fill < 0 || (halves.length === 2 && fill < 1) || (halves.length === 1 && fill !== 0)) return null;
  return [...left, ...new Array<number>(fill).fill(0), ...right];
};

/** A hostname's IPv6 brackets (URL.hostname keeps them around a literal). */
const withoutBrackets = (host: string): string => host.replace(/^\[(.*)\]$/, "$1");

/** An address on the gateway's own local network: loopback, RFC 1918,
 * link-local or unique-local space (an IPv4-mapped IPv6 address by its
 * embedded IPv4). A lan.* call or a script reaches nothing else, so what it
 * was handed (a saved device secret among its args) cannot be sent off the
 * user's network. */
export const lanAddress = (raw: string): boolean => {
  const address = withoutBrackets(raw);
  const v4 = ipv4Bytes(address);
  if (v4) {
    const [a, b] = v4;
    return a === 10 || a === 127 || (a === 192 && b === 168) || (a === 172 && b >= 16 && b <= 31);
  }
  const v6 = ipv6Groups(address.toLowerCase());
  if (!v6) return false;
  if (v6.every((group, index) => (index === 7 ? group === 1 : group === 0))) return true;
  if (v6.slice(0, 5).every((group) => group === 0) && v6[5] === 0xffff) {
    return lanAddress(`${v6[6] >>> 8}.${v6[6] & 0xff}.${v6[7] >>> 8}.${v6[7] & 0xff}`);
  }
  return (v6[0] & 0xffc0) === 0xfe80 || (v6[0] & 0xfe00) === 0xfc00;
};

/** Resolves `host` to the one local-network address the request then connects
 * to: every answer must be a local-network address, and the caller pins the
 * first, so a name that answers differently by the time the connection opens
 * (DNS rebinding) still reaches the network that was checked. */
export async function lanResolve(host: string): Promise<string> {
  const literal = withoutBrackets(host);
  if (isIP(literal)) {
    if (!lanAddress(literal)) throw new Error(`lan calls reach only the gateway's local network, not ${host}`);
    return literal;
  }
  const answers = await lookup(host, { all: true });
  if (answers.length === 0) throw new Error(`no address answers for ${host}`);
  for (const { address } of answers) {
    if (!lanAddress(address)) throw new Error(`lan calls reach only the gateway's local network, not ${host}`);
  }
  return answers[0].address;
}

/** requireLanHost for callers inside Effect. */
export function requireLanHost(host: string): Effect.Effect<string, Error> {
  return Effect.tryPromise({ try: () => lanResolve(host), catch: toError });
}

/** The address a script call may reach, when the request carried the hosts
 * its secrets are bound to (`allowed_hosts` in the lan_script params): every
 * lan.* call must resolve to one of them, so no arg spelling — a port, a
 * path, a differently-named host field — steers the credential anywhere
 * else. Returns the pinned address the call then connects to. */
export async function requireAllowedHost(host: string, allowed: string[]): Promise<string> {
  const address = await lanResolve(host);
  for (const one of allowed) {
    // A bound host that will not resolve right now is not this call's
    // answer: the rest still are.
    try {
      if (address === (await lanResolve(one))) return address;
    } catch {
      /* try the next bound host */
    }
  }
  throw new Error(`this script's secrets reach only ${allowed.join(", ")}, not ${host}`);
}

/** Go's canonical header key form (Content-Type), as the Go connector reported response headers. */
const canonicalHeaderKey = (key: string) => key.split("-").map((part) => (part ? part[0].toUpperCase() + part.slice(1).toLowerCase() : part)).join("-");

export function performHttpRequest(params: Record<string, unknown>, limits: HttpLimits): Effect.Effect<Record<string, any>, Error> {
  return Effect.gen(function* () {
    const method = defaultString(stringParam(params, "method"), "POST").toUpperCase();
    if (!["GET", "POST", "PUT", "PATCH", "DELETE"].includes(method)) return yield* Effect.fail(new Error(`unsupported HTTP method: ${method}`));
    const rawUrl = stringParam(params, "url");
    if (!rawUrl) return yield* Effect.fail(new Error("'url' is required"));
    let parsed: URL;
    try {
      parsed = new URL(rawUrl);
    } catch {
      return yield* Effect.fail(new Error("'url' must be an absolute http or https URL"));
    }
    if (!parsed.host) return yield* Effect.fail(new Error("'url' must be an absolute http or https URL"));
    if (parsed.protocol !== "http:" && parsed.protocol !== "https:") return yield* Effect.fail(new Error("'url' must use http or https"));
    // User info spells a different host: `http://a@b/` reaches b, whatever
    // the string before it names. No lan URL carries any.
    if (parsed.username || parsed.password) return yield* Effect.fail(new Error("'url' must not carry user info"));
    const pinnedAddress = limits.lanOnly ? yield* requireLanHost(parsed.hostname) : undefined;
    let timeout = Duration.seconds(intParam(params, "timeout_seconds", 0));
    if (Duration.toMillis(timeout) <= 0) timeout = limits.defaultTimeout;
    if (limits.maxTimeout && Duration.isGreaterThan(timeout, limits.maxTimeout)) timeout = limits.maxTimeout;
    const body = stringParam(params, "body");
    const headers = new Headers();
    for (const [key, value] of Object.entries(mapParam(params, "headers"))) if (key) headers.set(key, stringFromAny(value));
    if (body && !headers.has("content-type")) headers.set("content-type", "application/json");
    let limit = intParam(params, "max_bytes", limits.maxBytes);
    if (limit <= 0 || limit > limits.maxBytes) limit = limits.maxBytes;
    const outcome = yield* Effect.tryPromise({
      try: async (signal) => {
        const responseHeaders: Record<string, string[]> = {};
        const pushHeader = (key: string, value: string) => {
          (responseHeaders[canonicalHeaderKey(key)] ??= []).push(value);
        };
        let status: number;
        let read: (cap: number) => Promise<{ raw: Buffer; truncated: boolean }>;
        if (pinnedAddress === undefined) {
          const response = await fetch(rawUrl, { method, headers, body: method === "GET" || method === "HEAD" ? undefined : body, redirect: "manual", signal });
          response.headers.forEach((value, key) => pushHeader(key, value));
          status = response.status;
          const reader = response.body?.getReader();
          read = async (cap: number) => {
            const chunks: Buffer[] = [];
            let total = 0;
            while (reader && total <= cap) {
              const { value, done } = await reader.read();
              if (done) break;
              chunks.push(Buffer.from(value));
              total += value.length;
            }
            await reader?.cancel().catch(() => {});
            const raw = Buffer.concat(chunks);
            return { raw: raw.subarray(0, cap), truncated: raw.length > cap };
          };
        } else {
          // The connection opens on the checked address only. The request
          // itself still names the original host, and a redirect is reported,
          // never followed, so nothing off the user's network is reached even
          // when the name answers differently by the time it resolves again.
          const isHttps = parsed.protocol === "https:";
          const transport = isHttps ? httpsRequest : nodeHttpRequest;
          const headerObject: Record<string, string> = {};
          headers.forEach((value, key) => {
            headerObject[key] = value;
          });
          // The request's own Host (always the hop's) never survives; the
          // target's host does.
          delete headerObject.host;
          const sniHost = withoutBrackets(parsed.hostname);
          const response = await new Promise<IncomingMessage>((resolve, reject) => {
            const request = transport(
              {
                host: pinnedAddress,
                family: isIP(pinnedAddress) === 6 ? 6 : 4,
                port: parsed.port ? Number(parsed.port) : isHttps ? 443 : 80,
                method,
                path: `${parsed.pathname}${parsed.search}`,
                headers: { ...headerObject, host: parsed.host },
                // An IP literal is no TLS server name (RFC 6066): the literal
                // itself, no SNI.
                ...(isHttps && isIP(sniHost) === 0 ? { servername: sniHost } : {}),
                signal,
              },
              resolve,
            );
            request.on("error", reject);
            if (body && method !== "GET" && method !== "HEAD") request.write(body);
            request.end();
          });
          for (const [key, value] of Object.entries(response.headers ?? {})) {
            if (value === undefined) continue;
            for (const entry of Array.isArray(value) ? value : [value]) pushHeader(key, entry);
          }
          status = response.statusCode ?? 0;
          read = (cap: number) =>
            new Promise((resolve, reject) => {
              const chunks: Buffer[] = [];
              let total = 0;
              const finish = (truncated: boolean) => {
                response.off("data", onData);
                response.off("end", onEnd);
                response.off("error", reject);
                response.off("close", onClose);
                resolve({ raw: Buffer.concat(chunks).subarray(0, cap), truncated });
              };
              const onData = (chunk: Buffer) => {
                chunks.push(chunk);
                total += chunk.length;
                if (total > cap) {
                  response.destroy();
                  finish(true);
                }
              };
              const onEnd = () => finish(false);
              // A connection that goes mid-answer fails the request at once,
              // instead of waiting out the timeout.
              const onClose = () => {
                if (!response.complete) {
                  response.destroy();
                  reject(new Error("the connection closed before the answer was complete"));
                }
              };
              response.on("data", onData);
              response.on("end", onEnd);
              response.on("error", reject);
              response.on("close", onClose);
            });
        }
        const { raw, truncated } = await read(limit);
        return { status, headers: responseHeaders, body: raw.toString("utf8"), truncated, final_url: rawUrl, method, body_bytes: raw.length };
      },
      catch: toError,
    }).pipe(Effect.timeoutOption(timeout));
    if (outcome._tag === "None") return yield* Effect.fail(new Error(`context deadline exceeded (Client.Timeout exceeded after ${Duration.toSeconds(timeout)}s)`));
    return outcome.value;
  });
}

export const httpRequest = (params: Record<string, unknown>) => performHttpRequest(params, { defaultTimeout: Duration.seconds(120), maxBytes: HTTP_REQUEST_MAX_BYTES });

export const lanHttpRequest = (params: Record<string, unknown>) =>
  performHttpRequest(params, { defaultTimeout: LAN_GATEWAY_DEFAULT_TIMEOUT, maxTimeout: Duration.seconds(LAN_GATEWAY_MAX_TIMEOUT_SECONDS), maxBytes: LAN_GATEWAY_MAX_BYTES, lanOnly: true });

/** Sends one datagram and collects replies from the destination host until the count, size or time runs out. */
export function udpRequest(params: Record<string, unknown>): Effect.Effect<{ responses: Array<{ from: string; payload_b64: string }>; timed_out: boolean }, Error> {
  return Effect.gen(function* () {
    const host = stringParam(params, "host");
    if (!host) return yield* Effect.fail(new Error("'host' is required"));
    const port = intParam(params, "port", 0);
    if (port < 1 || port > 65535) return yield* Effect.fail(new Error("'port' must be between 1 and 65535"));
    const encoded = stringParam(params, "payload_b64");
    const payload = Buffer.from(encoded, "base64");
    if (payload.length === 0 || !/^[A-Za-z0-9+/]*={0,2}$/.test(encoded) || encoded.length % 4 !== 0) return yield* Effect.fail(new Error("'payload_b64' must be non-empty base64"));
    if (payload.length > LAN_UDP_MAX_PAYLOAD_BYTES) return yield* Effect.fail(new Error("'payload_b64' exceeds 1472 bytes"));
    let timeoutMs = intParam(params, "timeout_ms", 0);
    if (timeoutMs <= 0) timeoutMs = LAN_UDP_DEFAULT_TIMEOUT_MS;
    timeoutMs = Math.min(timeoutMs, LAN_UDP_MAX_TIMEOUT_MS);
    let maxResponses = intParam(params, "max_responses", LAN_UDP_MAX_RESPONSES);
    if (maxResponses <= 0 || maxResponses > LAN_UDP_MAX_RESPONSES) maxResponses = LAN_UDP_MAX_RESPONSES;
    const address = yield* requireLanHost(host);
    const family = isIP(address) === 6 ? "udp6" : "udp4";
    const responses: Array<{ from: string; payload_b64: string }> = [];
    let total = 0;
    const socket = createSocket(family);
    const full = yield* Effect.callback<boolean, Error>((resume) => {
      socket.on("error", (error) => resume(Effect.fail(error)));
      socket.on("message", (message, from) => {
        if (from.address !== address) return;
        if (total + message.length > LAN_UDP_MAX_RESPONSE_BYTES) return resume(Effect.succeed(true));
        total += message.length;
        const fromText = family === "udp6" ? `[${from.address}]:${from.port}` : `${from.address}:${from.port}`;
        responses.push({ from: fromText, payload_b64: message.toString("base64") });
        if (responses.length >= maxResponses) resume(Effect.succeed(true));
      });
      socket.send(payload, port, address, (error) => error && resume(Effect.fail(error)));
    }).pipe(
      Effect.timeoutOption(Duration.millis(timeoutMs)),
      Effect.ensuring(Effect.sync(() => socket.close())),
    );
    return { responses, timed_out: full._tag === "None" };
  });
}
