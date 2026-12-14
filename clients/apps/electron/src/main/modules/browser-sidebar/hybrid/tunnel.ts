import { clockTimeoutSignal, realMainClock, type MainClock } from "../../../clock";
import { request as httpRequest, type IncomingMessage } from "node:http";
import { request as httpsRequest } from "node:https";
import { isIP, type Socket } from "node:net";
import type { Duplex } from "node:stream";
import { connect as tlsConnect } from "node:tls";
import { WebSocket, type RawData } from "ws";
import { proxyQueryUrl, stationProxy } from "../../connector-runtime/system-proxy";
import {
  CableHandshake,
  cableConnectUrl,
  cableMessageType,
  parsePostHandshake,
  type CableAdvert,
  type CableCrypter,
  type CableQrSession,
} from "./cable";

export class CableTransportError extends Error {
  constructor(
    message: string,
    /** The phone closed the tunnel; a phone does so when its user cancels. */
    readonly phoneClosed = false
  ) {
    super(message);
    this.name = "CableTransportError";
  }
}

export interface CableCtapReply {
  status: number;
  /** The CBOR body after the status byte. Empty when the status is an error. */
  body: Uint8Array;
}

export interface CableTransaction {
  session: CableQrSession;
  advert: CableAdvert;
  /** Builds the one CTAP command from the phone's getInfo: `cmd ‖ CBOR`. */
  command(getInfo: Map<number, unknown>): Uint8Array;
  signal: AbortSignal;
  /** Called once the handshake succeeded and the phone waits for the user. */
  onConnected?: (() => void) | undefined;
  /** Replaces `wss://<tunnel domain>` for tests; the path stays the same. */
  tunnelOrigin?: string | undefined;
  /** Chromium has no tunnel timer of its own; this bounds connect and handshake. */
  connectTimeoutMs?: number | undefined;
  clock?: MainClock | undefined;
  /**
   * The system's proxy for a URL, in Chromium's form (`session.resolveProxy`).
   * The tunnel goes through an HTTP or HTTPS proxy first, and directly when
   * the proxy does not reach the tunnel server.
   */
  resolveProxy?: ((url: string) => Promise<string>) | undefined;
  /** Proxy failures, without keys or tunnel ids. */
  logger?: Pick<Console, "warn"> | undefined;
}

const fidoCableProtocol = "fido.cable";
const maxMessageBytes = 1 << 20;

/**
 * Runs one QR-initiated transaction: connect, handshake, read the phone's
 * getInfo, send one CTAP command, and return its reply. Phones accept a single
 * command per tunnel, so getInfo is never sent over the wire.
 */
export async function runCableTransaction({
  session,
  advert,
  command,
  signal,
  onConnected,
  tunnelOrigin,
  connectTimeoutMs = 30_000,
  clock = realMainClock,
  resolveProxy,
  logger,
}: CableTransaction): Promise<CableCtapReply> {
  let url = cableConnectUrl(session, advert);
  if (tunnelOrigin) url = url.replace(`wss://${advert.domain}`, tunnelOrigin);
  const tunnel = await proxiedConnection({
    url,
    resolveProxy,
    logger,
    signal,
    clock,
    timeoutMs: Math.min(connectTimeoutMs, proxyConnectTimeoutMs),
  });
  if (signal.aborted) {
    tunnel?.destroy();
    signal.throwIfAborted();
  }
  let socket: WebSocket;
  try {
    socket = new WebSocket(url, fidoCableProtocol, {
      // `ws` makes its request on this connection instead of dialing.
      ...(tunnel ? { createConnection: () => tunnel.take() as Socket } : {}),
      followRedirects: false,
      handshakeTimeout: connectTimeoutMs,
      maxPayload: maxMessageBytes,
      origin: `wss://${advert.domain}`,
    });
  } catch (error) {
    tunnel?.destroy();
    throw asTransportError(error);
  }
  const messages = new MessageQueue(socket, signal);
  try {
    await new Promise<void>((resolve, reject) => {
      socket.once("open", () => resolve());
      socket.once("error", (error) =>
        // Closing the socket on abort fails the upgrade; the abort is the reason.
        reject(
          signal.aborted
            ? (signal.reason ?? new DOMException("Aborted", "AbortError"))
            : new CableTransportError(error.message)
        )
      );
      socket.once("unexpected-response", (_request, response) =>
        reject(
          new CableTransportError(`The tunnel answered HTTP ${response.statusCode}.`)
        )
      );
    });
    if (socket.protocol !== fidoCableProtocol) {
      throw new CableTransportError("The tunnel did not select the caBLE protocol.");
    }
    const handshake = new CableHandshake(session, advert);
    socket.send(handshake.message);
    const deadline = clockTimeoutSignal(clock, connectTimeoutMs);
    let crypter: CableCrypter;
    try {
      crypter = handshake.finish(await messages.next(deadline));
    } catch (error) {
      throw asTransportError(error);
    }
    const { revision, getInfo } = parsePostHandshake(
      decryptOrFail(crypter, await messages.next(deadline))
    );
    // A request the phone cannot answer fails before the user is told to look at it.
    const frame = command(getInfo);
    onConnected?.();

    socket.send(
      crypter.encrypt(
        revision === 1
          ? Buffer.concat([Buffer.from([cableMessageType.ctap]), frame])
          : frame
      )
    );
    for (;;) {
      const plaintext = decryptOrFail(crypter, await messages.next());
      let reply = plaintext;
      if (revision === 1) {
        const type = plaintext[0];
        // Phones send linking updates before the reply; they need no answer.
        if (type === cableMessageType.update) continue;
        if (type !== cableMessageType.ctap) {
          throw new CableTransportError("The phone sent an unexpected message.");
        }
        reply = plaintext.subarray(1);
      }
      if (reply.length === 0) {
        throw new CableTransportError("The phone sent an empty reply.");
      }
      if (revision === 1) {
        socket.send(crypter.encrypt(Buffer.from([cableMessageType.shutdown])));
      }
      return { status: reply[0]!, body: reply.subarray(1) };
    }
  } finally {
    messages.dispose();
    socket.close();
  }
}

/** A proxy that does not answer within this is skipped. */
const proxyConnectTimeoutMs = 10_000;

/** The proxy did not open a tunnel; the connection is made directly. */
class ProxyUnavailableError extends Error {}

/** An open tunnel through the proxy, ready for the WebSocket request. */
interface ProxyTunnel {
  /** Hands the connection over; throws a failure that came before. */
  take(): Duplex;
  destroy(): void;
}

/**
 * A tunnel to the tunnel server through the system's proxy, or undefined to
 * connect directly: no proxy, a proxy lookup that failed or took too long, or
 * a proxy that failed before it answered CONNECT with 200.
 */
async function proxiedConnection({
  url,
  resolveProxy,
  logger,
  signal,
  clock,
  timeoutMs,
}: {
  url: string;
  resolveProxy: CableTransaction["resolveProxy"];
  logger: CableTransaction["logger"];
  signal: AbortSignal;
  clock: MainClock;
  timeoutMs: number;
}): Promise<ProxyTunnel | undefined> {
  if (!resolveProxy) return undefined;
  const answer = await lookUpProxy(
    resolveProxy,
    proxyQueryUrl(url),
    signal,
    clock,
    timeoutMs
  );
  if (answer === "timeout") {
    logger?.warn(
      `[browser-passkeys] the proxy lookup took more than ${timeoutMs / 1000} seconds; connecting directly`
    );
    return undefined;
  }
  const proxy = answer === undefined ? undefined : stationProxy(answer);
  if (!proxy) return undefined;
  try {
    return await connectThroughHttpProxy({ proxy, url, signal, clock, timeoutMs });
  } catch (error) {
    if (!(error instanceof ProxyUnavailableError)) throw error;
    logger?.warn(
      `[browser-passkeys] the proxy ${new URL(proxy).host} did not open the tunnel (${error.message}); connecting directly`
    );
    return undefined;
  }
}

/** Chromium's proxy answer, undefined when the lookup failed, or "timeout". */
function lookUpProxy(
  resolveProxy: (url: string) => Promise<string>,
  url: string,
  signal: AbortSignal,
  clock: MainClock,
  timeoutMs: number
) {
  return new Promise<string | undefined>((resolve, reject) => {
    signal.throwIfAborted();
    let settled = false;
    const finish = (settle: () => void) => {
      if (settled) return;
      settled = true;
      cancelTimer();
      signal.removeEventListener("abort", onAbort);
      settle();
    };
    const cancelTimer = clock.setTimer(timeoutMs, () =>
      finish(() => resolve("timeout"))
    );
    const onAbort = () =>
      finish(() => reject(signal.reason ?? new DOMException("Aborted", "AbortError")));
    signal.addEventListener("abort", onAbort, { once: true });
    let lookup: Promise<string>;
    try {
      lookup = resolveProxy(url);
    } catch {
      finish(() => resolve(undefined));
      return;
    }
    lookup.then(
      (answer) => finish(() => resolve(answer)),
      () => finish(() => resolve(undefined))
    );
  });
}

const unbracket = (host: string) => host.replace(/^\[(.*)\]$/u, "$1");

/**
 * Opens a CONNECT tunnel through an HTTP or HTTPS proxy to the host of a `ws:`
 * or `wss:` URL and, for `wss:`, completes TLS with the tunnel server in it.
 * Fails with `ProxyUnavailableError` before the proxy's 200, with
 * `CableTransportError` after it, and with the abort reason when `signal`
 * aborts. Every failure closes the connection to the proxy.
 */
function connectThroughHttpProxy({
  proxy,
  url,
  signal,
  clock,
  timeoutMs,
}: {
  proxy: string;
  url: string;
  signal: AbortSignal;
  clock: MainClock;
  timeoutMs: number;
}): Promise<ProxyTunnel> {
  const target = new URL(url);
  const secure = target.protocol === "wss:";
  const port = target.port || (secure ? "443" : "80");
  const authority = `${target.hostname}:${port}`;
  const proxyUrl = new URL(proxy);
  const proxyHost = unbracket(proxyUrl.hostname);
  const httpsProxy = proxyUrl.protocol === "https:";
  return new Promise<ProxyTunnel>((resolve, reject) => {
    signal.throwIfAborted();
    const request = (httpsProxy ? httpsRequest : httpRequest)({
      host: proxyHost,
      port: proxyUrl.port || (httpsProxy ? 443 : 80),
      method: "CONNECT",
      path: authority,
      headers: { host: authority },
      agent: false,
      // Without it Node checks the proxy's certificate against the Host header.
      ...(httpsProxy ? { servername: isIP(proxyHost) ? "" : proxyHost } : {}),
    });
    /** The connection to the tunnel server once the proxy answered 200. */
    let tunnel: Duplex | undefined;
    let settled = false;
    const finish = (error: unknown, done?: Duplex) => {
      if (settled) return;
      settled = true;
      cancelTimer();
      signal.removeEventListener("abort", onAbort);
      if (done) {
        resolve(handOver(done));
        return;
      }
      tunnel?.destroy();
      request.destroy();
      reject(error);
    };
    const cancelTimer = clock.setTimer(timeoutMs, () =>
      finish(
        tunnel
          ? new CableTransportError(
              "The tunnel did not answer through the proxy in time."
            )
          : new ProxyUnavailableError(`no answer in ${timeoutMs / 1000} seconds`)
      )
    );
    const onAbort = () =>
      finish(signal.reason ?? new DOMException("Aborted", "AbortError"));
    signal.addEventListener("abort", onAbort, { once: true });
    const unavailable = (reason: string) => {
      if (!tunnel) finish(new ProxyUnavailableError(reason));
    };
    request.on("error", (error) => unavailable(error.message));
    request.once("close", () => unavailable("closed before answering CONNECT"));
    request.once("response", (response: IncomingMessage) => {
      response.resume();
      unavailable(`HTTP ${response.statusCode}`);
    });
    request.once(
      "connect",
      (response: IncomingMessage, socket: Socket, head: Buffer) => {
        if (settled) {
          socket.destroy();
          return;
        }
        if (response.statusCode !== 200) {
          socket.destroy();
          unavailable(`HTTP ${response.statusCode}`);
          return;
        }
        tunnel = socket;
        const failed = (error: Error) =>
          finish(
            new CableTransportError(
              `The tunnel failed through the proxy: ${error.message}`
            )
          );
        socket.on("error", failed);
        if (!secure) {
          if (head.length > 0) socket.unshift(head);
          finish(undefined, socket);
          return;
        }
        // A TLS server does not speak first: bytes here are the proxy's own.
        if (head.length > 0) {
          failed(new Error("the proxy sent data in the tunnel before TLS started"));
          return;
        }
        const secured = tlsConnect({
          socket,
          ...(isIP(unbracket(target.hostname)) ? {} : { servername: target.hostname }),
          rejectUnauthorized: true,
          ALPNProtocols: ["http/1.1"],
        });
        tunnel = secured;
        secured.on("error", failed);
        secured.once("secureConnect", () => finish(undefined, secured));
      }
    );
    request.end();
  });
}

/**
 * Keeps the failures of an open tunnel until `ws` takes it: none may go
 * unheard between here and the WebSocket request, and one that came first
 * fails the request.
 */
function handOver(connection: Duplex): ProxyTunnel {
  let early: Error | undefined;
  connection.removeAllListeners("error");
  connection.on("error", (error: Error) => {
    early ??= error;
  });
  // A clean close gives no error, and `ws` would wait on a dead connection.
  const onClose = () => {
    early ??= new Error("closed before the WebSocket handshake");
  };
  connection.once("end", onClose);
  connection.once("close", onClose);
  return {
    take() {
      connection.off("end", onClose);
      connection.off("close", onClose);
      if (early || connection.destroyed || !connection.writable) {
        connection.destroy();
        throw new CableTransportError(
          `The tunnel failed through the proxy: ${early?.message ?? "closed before the WebSocket handshake"}`
        );
      }
      return connection;
    },
    destroy: () => connection.destroy(),
  };
}

function asTransportError(error: unknown) {
  return error instanceof CableTransportError || isAbortError(error)
    ? error
    : new CableTransportError(error instanceof Error ? error.message : String(error));
}

function isAbortError(error: unknown) {
  return (
    error instanceof DOMException || (error as Error | undefined)?.name === "AbortError"
  );
}

function decryptOrFail(crypter: CableCrypter, ciphertext: Buffer) {
  try {
    return crypter.decrypt(ciphertext);
  } catch (error) {
    throw asTransportError(error);
  }
}

/** Binary messages from the socket, read one at a time. */
class MessageQueue {
  readonly #queued: Buffer[] = [];
  readonly #waiters: Array<{
    resolve(message: Buffer): void;
    reject(error: unknown): void;
  }> = [];
  #failure: unknown;
  readonly #socket: WebSocket;
  readonly #onAbort: () => void;
  readonly #signal: AbortSignal;

  constructor(socket: WebSocket, signal: AbortSignal) {
    this.#socket = socket;
    this.#signal = signal;
    socket.on("message", (data: RawData, isBinary: boolean) => {
      if (!isBinary) {
        this.#fail(new CableTransportError("The tunnel sent a text message."));
        return;
      }
      const message = Array.isArray(data)
        ? Buffer.concat(data)
        : Buffer.from(data as ArrayBuffer);
      const waiter = this.#waiters.shift();
      if (waiter) waiter.resolve(message);
      else this.#queued.push(message);
    });
    socket.on("close", () =>
      this.#fail(new CableTransportError("The phone closed the connection.", true))
    );
    socket.on("error", (error) => this.#fail(new CableTransportError(error.message)));
    this.#onAbort = () => {
      this.#fail(signal.reason ?? new DOMException("Aborted", "AbortError"));
      socket.close();
    };
    if (signal.aborted) this.#onAbort();
    else signal.addEventListener("abort", this.#onAbort, { once: true });
  }

  next(deadline?: AbortSignal): Promise<Buffer> {
    const queued = this.#queued.shift();
    if (queued) return Promise.resolve(queued);
    if (this.#failure !== undefined) return Promise.reject(this.#failure);
    return new Promise((resolve, reject) => {
      const waiter = {
        resolve: (message: Buffer) => {
          deadline?.removeEventListener("abort", onDeadline);
          resolve(message);
        },
        reject: (error: unknown) => {
          deadline?.removeEventListener("abort", onDeadline);
          reject(error);
        },
      };
      const onDeadline = () => {
        const index = this.#waiters.indexOf(waiter);
        if (index !== -1) this.#waiters.splice(index, 1);
        reject(new CableTransportError("The phone did not answer in time."));
      };
      if (deadline?.aborted) {
        onDeadline();
        return;
      }
      deadline?.addEventListener("abort", onDeadline, { once: true });
      this.#waiters.push(waiter);
    });
  }

  #fail(error: unknown) {
    if (this.#failure !== undefined) return;
    this.#failure = error;
    for (const waiter of this.#waiters.splice(0)) waiter.reject(error);
  }

  dispose() {
    this.#signal.removeEventListener("abort", this.#onAbort);
    this.#socket.removeAllListeners("message");
  }
}
