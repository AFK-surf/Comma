import { decode } from "cborg";
import { execFileSync } from "node:child_process";
import { createHash, createPublicKey, verify } from "node:crypto";
import { createServer, type Server } from "node:http";
import { createServer as createHttpsServer } from "node:https";
import {
  connect,
  createServer as createTcpServer,
  type AddressInfo,
  type Server as NetServer,
  type Socket,
} from "node:net";
import {
  createServer as createTlsServer,
  getCACertificates,
  setDefaultCACertificates,
} from "node:tls";
import { afterAll, afterEach, beforeAll, describe, expect, it } from "vitest";
import { realMainClock, type MainClock } from "../clock";
import {
  HybridPasskeys,
  pageCredentialRequestSchema,
  type CableScanListener,
  type CableScanner,
  type PageCredentialRequest,
} from "../modules/browser-sidebar/hybrid";
import { encodeCbor } from "../modules/browser-sidebar/hybrid/cable";
import {
  clientDataJson,
  ctapCommand,
  pageCredential,
} from "../modules/browser-sidebar/hybrid/webauthn";
import { startCablePhone, type CablePhone } from "../../test-support/cable-phone";

const origin = "https://login.example.com";
const fromBase64Url = (value: string) => Buffer.from(value, "base64url");

/** The adverts nearby phones broadcast; a stranger's phone is always there. */
class Airwaves implements CableScanner {
  readonly adverts: Uint8Array[] = [Buffer.alloc(20, 0x5a)];
  readonly scanning = new Set<CableScanListener>();

  scan(listener: CableScanListener, signal: AbortSignal) {
    this.scanning.add(listener);
    signal.addEventListener("abort", () => this.scanning.delete(listener), {
      once: true,
    });
    queueMicrotask(() => {
      listener.state("on");
      for (const advert of this.adverts) listener.advert(advert);
    });
  }
}

const phones: CablePhone[] = [];
afterEach(async () => {
  await Promise.all(phones.splice(0).map((phone) => phone.close()));
});

async function setUp({
  resolveProxy,
  clock,
  tunnelOrigin,
}: {
  resolveProxy?: (url: string) => Promise<string>;
  clock?: MainClock;
  tunnelOrigin?: (phone: CablePhone) => Promise<string>;
} = {}) {
  const phone = await startCablePhone();
  phones.push(phone);
  const air = new Airwaves();
  const warnings: string[] = [];
  const passkeys = new HybridPasskeys({
    scanner: air,
    tunnelOrigin: (await tunnelOrigin?.(phone)) ?? phone.tunnelOrigin,
    resolveProxy,
    clock,
    logger: { info: () => {}, warn: (line: string) => warnings.push(line) },
  });
  const states: string[] = [];
  let scanned: string | undefined;
  /** Runs a request while the user scans each QR code with the phone. */
  const run = (request: PageCredentialRequest, signal = new AbortController().signal) =>
    passkeys.run({
      origin,
      request,
      signal,
      onState: (state) => {
        states.push(state.phase === "scan" ? `scan:${state.bluetooth}` : state.phase);
        if (state.phase === "scan" && state.qr !== scanned) {
          scanned = state.qr;
          air.adverts.push(phone.scan(state.qr));
        }
      },
    });
  return { phone, air, passkeys, states, run, warnings };
}

const creation: PageCredentialRequest = {
  kind: "create",
  options: {
    challenge: "Y3JlYXRl",
    rp: { id: "example.com", name: "Example" },
    user: { id: "dXNlci0x", name: "ada@example.com" },
    pubKeyCredParams: [{ alg: -7, type: "public-key" }],
    authenticatorSelection: { residentKey: "required" },
    extensions: { credProps: true },
  },
};

describe("hybrid passkeys", () => {
  it("creates a passkey on the phone and signs in with it", async () => {
    const { phone, states, run } = await setUp();

    const created = await run(creation);
    expect(states).toEqual(["scan:pending", "scan:on", "connecting", "phone"]);
    expect(
      JSON.parse(fromBase64Url(created.response.clientDataJSON).toString())
    ).toEqual({
      type: "webauthn.create",
      challenge: "Y3JlYXRl",
      origin,
      crossOrigin: false,
    });
    const attestation = decode(fromBase64Url(created.response.attestationObject!), {
      useMaps: true,
    }) as Map<string, unknown>;
    expect(attestation.get("fmt")).toBe("none");
    expect(created.response.transports).toEqual(["hybrid", "internal"]);
    expect(created.clientExtensionResults).toEqual({ credProps: { rk: true } });
    // iPhones refuse a request without a display name.
    expect(
      (phone.commands[0]!.request.get(3) as Map<string, unknown>).get("displayName")
    ).toBe("");

    const assertion = await run({
      kind: "get",
      options: { challenge: "Z2V0", rpId: "example.com" },
    });
    expect(assertion.id).toBe(created.id);
    expect(assertion.response.userHandle).toBe("dXNlci0x");
    // The check the site's server runs with the key it stored at creation.
    const publicKey = createPublicKey({
      key: fromBase64Url(created.response.publicKey!),
      format: "der",
      type: "spki",
    });
    const signedData = Buffer.concat([
      fromBase64Url(assertion.response.authenticatorData),
      createHash("sha256")
        .update(fromBase64Url(assertion.response.clientDataJSON))
        .digest(),
    ]);
    expect(
      verify(
        "sha256",
        signedData,
        publicKey,
        fromBase64Url(assertion.response.signature!)
      )
    ).toBe(true);
  });

  it("gives the page the error a browser gives when the phone refuses", async () => {
    const { phone, run } = await setUp();

    phone.deny = 0x19;
    await expect(run(creation)).rejects.toMatchObject({ name: "InvalidStateError" });
    phone.deny = 0x27;
    await expect(run(creation)).rejects.toMatchObject({ name: "NotAllowedError" });
    // A phone that hangs up after connecting ends the request without a
    // connection failure for the dialog to show.
    phone.deny = undefined;
    phone.hangUp = true;
    await expect(run(creation)).rejects.toMatchObject({
      name: "NotAllowedError",
      reason: undefined,
    });
  });

  it("refuses a relying party that is not the page's site", async () => {
    const { states, passkeys } = await setUp();
    const run = (pageOrigin: string, rpId: string) =>
      passkeys.run({
        origin: pageOrigin,
        request: { kind: "get", options: { challenge: "Z2V0", rpId } },
        signal: new AbortController().signal,
        onState: () => {},
      });

    await expect(run(origin, "google.com")).rejects.toMatchObject({
      name: "SecurityError",
    });
    await expect(run("https://someone.github.io", "github.io")).rejects.toMatchObject({
      name: "SecurityError",
    });
    await expect(run("http://example.com", "example.com")).rejects.toMatchObject({
      name: "SecurityError",
    });
    expect(states).toEqual([]);
  });

  it("stops scanning when the page cancels while the QR code shows", async () => {
    const { air, passkeys } = await setUp();
    const cancel = new AbortController();
    const reason = new DOMException("The page cancelled the request.", "AbortError");

    const result = passkeys.run({
      origin,
      request: creation,
      signal: cancel.signal,
      onState: () => {},
    });
    await Promise.resolve();
    expect(air.scanning.size).toBe(1);
    cancel.abort(reason);

    await expect(result).rejects.toBe(reason);
    expect(air.scanning.size).toBe(0);
  });
});

const rpId = "example.com";
const id = (byte: number, length = 16) =>
  Buffer.alloc(length, byte).toString("base64url");
const getRequest = (
  allowCredentials: Array<{ id: string; transports?: string[] }>
): PageCredentialRequest => ({
  kind: "get",
  options: { challenge: "Z2V0", rpId, allowCredentials },
});
const sentAllowList = (command: Uint8Array) =>
  (
    (decode(command.subarray(1), { useMaps: true }) as Map<number, unknown>).get(3) as
      | Array<Map<string, Uint8Array>>
      | undefined
  )?.map((entry) => Buffer.from(entry.get("id")!).toString("base64url"));
/** An assertion reply without the credential (member 1), as phones send for a one-entry list. */
const assertionWithoutCredential = () =>
  encodeCbor(
    new Map<number, unknown>([
      [
        2,
        Buffer.concat([
          createHash("sha256").update(rpId).digest(),
          Buffer.from([0x05]),
          Buffer.alloc(4),
        ]),
      ],
      [3, Buffer.from("signature")],
    ])
  );

describe("page options a phone can take", () => {
  it("accepts options as large as the ones Chromium accepts", () => {
    const large = "A".repeat(Math.ceil((2048 * 4) / 3));
    const request = {
      kind: "get",
      options: {
        challenge: large,
        rpId,
        allowCredentials: Array.from({ length: 80 }, (_, index) => ({
          id: index === 0 ? large : id(index),
          transports: ["internal", "hybrid"],
        })),
      },
    };
    expect(pageCredentialRequestSchema.safeParse(request).success).toBe(true);
  });

  it("sends the phone only the credentials it can use, and recognizes the one it used", () => {
    const clientData = clientDataJson("webauthn.get", "Z2V0", origin);
    const request = getRequest([
      { id: id(1), transports: ["internal"] },
      { id: id(2), transports: ["usb"] },
      { id: id(3), transports: ["internal", "hybrid"] },
    ]);
    const built = ctapCommand(request, rpId, clientData, new Map());
    expect(sentAllowList(built.command)).toEqual([id(3)]);

    const credential = pageCredential({
      request,
      rpId,
      clientData,
      status: 0,
      body: assertionWithoutCredential(),
      rk: false,
      getInfo: new Map(),
      allowCredentials: built.allowCredentials,
    });
    expect(credential.id).toBe(id(3));
  });

  it("treats the older transport name cable as hybrid", () => {
    const clientData = clientDataJson("webauthn.get", "Z2V0", origin);
    const request = getRequest([
      { id: id(1), transports: ["cable"] },
      { id: id(2), transports: ["internal"] },
      { id: id(3), transports: ["internal", "cable"] },
    ]);
    expect(
      sentAllowList(ctapCommand(request, rpId, clientData, new Map()).command)
    ).toEqual([id(1), id(3)]);
  });

  it("keeps the list within the phone's getInfo limits", () => {
    const clientData = clientDataJson("webauthn.get", "Z2V0", origin);
    const request = getRequest([
      { id: id(1, 200) },
      { id: id(2) },
      { id: id(3), transports: ["hybrid"] },
      { id: id(4) },
    ]);
    const getInfo = new Map<number, unknown>([
      [7, 2],
      [8, 128],
    ]);
    expect(
      sentAllowList(ctapCommand(request, rpId, clientData, getInfo).command)
    ).toEqual([id(2), id(3)]);
  });

  it("refuses a request whose credentials all need another authenticator", () => {
    const clientData = clientDataJson("webauthn.get", "Z2V0", origin);
    expect(() =>
      ctapCommand(
        getRequest([{ id: id(1), transports: ["internal"] }, { id: "" }]),
        rpId,
        clientData,
        new Map()
      )
    ).toThrow(expect.objectContaining({ name: "NotAllowedError" }));
  });
});

/** A clock whose proxy timers fire when the test says so. */
function proxyClock() {
  const timers: Array<() => void> = [];
  const clock: MainClock = {
    ...realMainClock,
    setTimer: (ms, run) => {
      if (ms !== 10_000) return realMainClock.setTimer(ms, run);
      timers.push(run);
      return () => {
        const index = timers.indexOf(run);
        if (index !== -1) timers.splice(index, 1);
      };
    },
  };
  return { clock, timers };
}

/** A lookup that answers only when the test says so. */
function pendingLookup() {
  const asked = Promise.withResolvers<void>();
  const answer = Promise.withResolvers<string>();
  return {
    asked: asked.promise,
    answer,
    resolveProxy: () => {
      asked.resolve();
      return answer.promise;
    },
  };
}

type ProxyMode =
  | "tunnel"
  | "refuse"
  | "hang"
  /** A 502 of the proxy's own in the same write as its 200. */
  | "garbage"
  /** A 502 of the proxy's own in answer to the TLS client hello. */
  | "garbage-later"
  /** A 200, then the connection closes at once. */
  | "close";

describe("hybrid passkeys behind a proxy", () => {
  const closers: Array<() => Promise<unknown>> = [];
  afterEach(async () => {
    await Promise.all(closers.splice(0).map((close) => close()));
  });

  /** Listens on loopback; the test's end closes the server and its connections. */
  async function listen(server: NetServer) {
    const sockets = new Set<Socket>();
    server.on("connection", (socket: Socket) => {
      sockets.add(socket);
      socket.on("close", () => sockets.delete(socket));
    });
    await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
    closers.push(async () => {
      for (const socket of sockets) socket.destroy();
      await new Promise((resolve) => server.close(resolve));
    });
    return (server.address() as AddressInfo).port;
  }

  /** An HTTP or HTTPS proxy on loopback that answers CONNECT as `mode` says. */
  async function startProxy(
    mode: ProxyMode,
    { https = false, host = "127.0.0.1" }: { https?: boolean; host?: string } = {}
  ) {
    const connects: string[] = [];
    const connected = Promise.withResolvers<void>();
    /** Settles once a client closed its connection to the proxy. */
    const hungUp = Promise.withResolvers<void>();
    const server: Server = https ? createHttpsServer(tls!) : createServer();
    server.on("connect", (request, client: Socket, head: Buffer) => {
      connects.push(request.url ?? "");
      connected.resolve();
      client.on("error", () => {});
      client.on("end", () => hungUp.resolve());
      client.on("close", () => hungUp.resolve());
      if (mode === "refuse") {
        client.end("HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n");
        return;
      }
      if (mode === "hang") return;
      if (mode === "garbage") {
        client.end(
          "HTTP/1.1 200 Connection Established\r\n\r\nHTTP/1.1 502 Bad Gateway\r\n\r\n"
        );
        return;
      }
      if (mode === "close") {
        client.end("HTTP/1.1 200 Connection Established\r\n\r\n");
        return;
      }
      if (mode === "garbage-later") {
        client.write("HTTP/1.1 200 Connection Established\r\n\r\n");
        client.once("data", () => client.end("HTTP/1.1 502 Bad Gateway\r\n\r\n"));
        return;
      }
      const [targetHost, port] = (request.url ?? "").split(/:(?=\d+$)/u);
      const upstream = connect(
        Number(port),
        targetHost!.replace(/^\[|\]$/gu, ""),
        () => {
          client.write("HTTP/1.1 200 Connection Established\r\n\r\n");
          if (head.length > 0) upstream.write(head);
          upstream.pipe(client);
          client.pipe(upstream);
        }
      );
      upstream.on("error", () => client.destroy());
      client.on("close", () => upstream.destroy());
    });
    const port = await listen(server);
    return {
      connects,
      connected: connected.promise,
      hungUp: hungUp.promise,
      answer: `${https ? "HTTPS" : "PROXY"} ${host}:${port}`,
    };
  }

  // A certificate for localhost that this process trusts, for TLS through the proxy.
  let tls: { cert: string; key: string } | undefined;
  const trusted = getCACertificates("default");
  beforeAll(() => {
    const pem = execFileSync(
      "openssl",
      [
        "req",
        "-x509",
        "-newkey",
        "ec",
        "-pkeyopt",
        "ec_paramgen_curve:prime256v1",
        "-nodes",
        "-days",
        "2",
        "-subj",
        "/CN=localhost",
        "-addext",
        "subjectAltName=DNS:localhost,IP:127.0.0.1",
        "-keyout",
        "-",
        "-out",
        "-",
      ],
      { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"] }
    );
    tls = {
      key: pem.match(
        /-----BEGIN PRIVATE KEY-----[\s\S]+?-----END PRIVATE KEY-----/u
      )![0],
      cert: pem.match(
        /-----BEGIN CERTIFICATE-----[\s\S]+?-----END CERTIFICATE-----/u
      )![0],
    };
    setDefaultCACertificates([...trusted, tls.cert]);
  });
  afterAll(() => setDefaultCACertificates(trusted));

  /** `wss://localhost:<port>` that ends TLS and passes the bytes to the phone. */
  async function tlsFront(phone: CablePhone) {
    const phonePort = Number(new URL(phone.tunnelOrigin).port);
    const server = createTlsServer(tls!, (client) => {
      const upstream = connect(phonePort, "127.0.0.1");
      client.on("error", () => upstream.destroy());
      client.on("close", () => upstream.destroy());
      upstream.on("error", () => client.destroy());
      client.pipe(upstream).pipe(client);
    });
    return `wss://localhost:${await listen(server)}`;
  }

  it("signs in through the system's proxy, over TLS as with the real tunnel server", async () => {
    const proxy = await startProxy("tunnel");
    const asked: string[] = [];
    const { run, warnings } = await setUp({
      resolveProxy: async (url) => {
        asked.push(url);
        return `${proxy.answer}; DIRECT`;
      },
      tunnelOrigin: tlsFront,
    });

    const created = await run(creation);
    const assertion = await run({ kind: "get", options: { challenge: "Z2V0", rpId } });
    expect(assertion.id).toBe(created.id);
    expect(proxy.connects).toEqual([
      expect.stringMatching(/^localhost:\d+$/u),
      expect.stringMatching(/^localhost:\d+$/u),
    ]);
    // Chromium is asked for the proxy of an HTTPS request to the tunnel.
    expect(asked[0]).toMatch(/^https:\/\/localhost:\d+\/cable\/connect\//u);
    expect(warnings).toEqual([]);
  });

  it.each(["localhost", "127.0.0.1"])(
    "signs in through an HTTPS proxy named %s",
    async (host) => {
      const proxy = await startProxy("tunnel", { https: true, host });
      const { run, warnings } = await setUp({
        resolveProxy: async () => proxy.answer,
        tunnelOrigin: tlsFront,
      });

      await expect(run(creation)).resolves.toMatchObject({
        authenticatorAttachment: "cross-platform",
      });
      expect(proxy.connects).toHaveLength(1);
      expect(warnings).toEqual([]);
    }
  );

  it.each(["garbage", "garbage-later"] as const)(
    "fails the request, without connecting directly, when the proxy answers 200 and then not TLS (%s)",
    async (mode) => {
      const proxy = await startProxy(mode);
      const { run, phone, warnings } = await setUp({
        resolveProxy: async () => proxy.answer,
        tunnelOrigin: tlsFront,
      });

      await expect(run(creation)).rejects.toMatchObject({
        name: "NotAllowedError",
        reason: "connection",
        message: expect.stringContaining("The tunnel failed through the proxy"),
      });
      expect(proxy.connects).toHaveLength(1);
      expect(phone.commands).toEqual([]);
      expect(warnings).toEqual([
        expect.stringContaining("tunnel failed: The tunnel failed through the proxy"),
      ]);
      await proxy.hungUp;
    }
  );

  it.each([
    ["ws:", async (phone: CablePhone) => phone.tunnelOrigin],
    ["wss:", tlsFront],
  ] as const)(
    "fails the request at once when the proxy closes the tunnel after its 200 (%s)",
    async (_scheme, tunnelOrigin) => {
      const proxy = await startProxy("close");
      const { run, phone } = await setUp({
        resolveProxy: async () => proxy.answer,
        tunnelOrigin,
      });

      await expect(run(creation)).rejects.toMatchObject({
        name: "NotAllowedError",
        reason: "connection",
      });
      expect(proxy.connects).toHaveLength(1);
      expect(phone.commands).toEqual([]);
    }
  );

  it("stops with the page's reason when it cancels while the tunnel has not upgraded", async () => {
    const upgrading = Promise.withResolvers<void>();
    const { passkeys, phone, air, warnings } = await setUp({
      tunnelOrigin: async () => {
        const server = createServer();
        // The upgrade request is held, never answered.
        server.on("upgrade", () => upgrading.resolve());
        return `ws://127.0.0.1:${await listen(server)}`;
      },
    });
    const cancel = new AbortController();
    const reason = new DOMException("The page cancelled the request.", "AbortError");

    const result = passkeys.run({
      origin,
      request: creation,
      signal: cancel.signal,
      onState: (state) => {
        if (state.phase === "scan" && air.adverts.length === 1) {
          air.adverts.push(phone.scan(state.qr));
        }
      },
    });
    await upgrading.promise;
    cancel.abort(reason);

    await expect(result).rejects.toBe(reason);
    expect(warnings).toEqual([]);
  });

  it("connects directly when the proxy is not there or refuses the tunnel", async () => {
    const refusing = await startProxy("refuse");
    const gone = createTcpServer();
    await new Promise<void>((resolve) => gone.listen(0, "127.0.0.1", resolve));
    const gonePort = (gone.address() as AddressInfo).port;
    await new Promise((resolve) => gone.close(resolve));
    let answer = refusing.answer;
    const { run, warnings } = await setUp({ resolveProxy: async () => answer });

    const created = await run(creation);
    expect(refusing.connects).toHaveLength(1);
    answer = `PROXY 127.0.0.1:${gonePort}`;
    const assertion = await run({ kind: "get", options: { challenge: "Z2V0", rpId } });
    expect(assertion.id).toBe(created.id);
    expect(warnings).toEqual([
      expect.stringContaining("HTTP 403"),
      expect.stringContaining("connecting directly"),
    ]);
  });

  it("connects directly when the proxy does not answer in time", async () => {
    const hanging = await startProxy("hang");
    const { clock, timers } = proxyClock();
    const { run, warnings } = await setUp({
      resolveProxy: async () => hanging.answer,
      clock,
    });

    const created = run(creation);
    await hanging.connected;
    timers.shift()!();
    await expect(created).resolves.toMatchObject({
      authenticatorAttachment: "cross-platform",
    });
    expect(warnings).toEqual([expect.stringContaining("no answer in 10 seconds")]);
    // The connection to the proxy is closed, not left open.
    await hanging.hungUp;
  });

  it("stops at once when the page cancels while the proxy has not answered", async () => {
    const hanging = await startProxy("hang");
    const { clock, timers } = proxyClock();
    const { passkeys, phone, air } = await setUp({
      resolveProxy: async () => hanging.answer,
      clock,
    });
    const cancel = new AbortController();
    const reason = new DOMException("The page cancelled the request.", "AbortError");

    const result = passkeys.run({
      origin,
      request: creation,
      signal: cancel.signal,
      onState: (state) => {
        if (state.phase === "scan" && air.adverts.length === 1) {
          air.adverts.push(phone.scan(state.qr));
        }
      },
    });
    await hanging.connected;
    cancel.abort(reason);

    await expect(result).rejects.toBe(reason);
    expect(timers).toEqual([]);
    await hanging.hungUp;
    expect(phone.commands).toEqual([]);
  });

  it("connects directly when the proxy lookup does not answer in time", async () => {
    const lookup = pendingLookup();
    const { clock, timers } = proxyClock();
    const { run, warnings } = await setUp({ resolveProxy: lookup.resolveProxy, clock });

    const created = run(creation);
    await lookup.asked;
    timers.shift()!();
    await expect(created).resolves.toMatchObject({
      authenticatorAttachment: "cross-platform",
    });
    expect(warnings).toEqual([
      expect.stringContaining("the proxy lookup took more than 10 seconds"),
    ]);
    // A late answer changes nothing.
    lookup.answer.reject(new Error("late"));
  });

  it("stops at once when the page cancels while the proxy lookup has not answered", async () => {
    const lookup = pendingLookup();
    const { clock, timers } = proxyClock();
    const { passkeys, phone, air } = await setUp({
      resolveProxy: lookup.resolveProxy,
      clock,
    });
    const cancel = new AbortController();
    const reason = new DOMException("The page cancelled the request.", "AbortError");

    const result = passkeys.run({
      origin,
      request: creation,
      signal: cancel.signal,
      onState: (state) => {
        if (state.phase === "scan" && air.adverts.length === 1) {
          air.adverts.push(phone.scan(state.qr));
        }
      },
    });
    await lookup.asked;
    cancel.abort(reason);

    await expect(result).rejects.toBe(reason);
    expect(timers).toEqual([]);
    expect(phone.commands).toEqual([]);
  });

  it("does not connect directly when the tunnel server itself refuses through the proxy", async () => {
    const proxy = await startProxy("tunnel");
    const { run, phone } = await setUp({
      resolveProxy: async () => proxy.answer,
      // A path the tunnel server does not know answers with a non-upgrade status.
      tunnelOrigin: async () => {
        const server = createServer((_request, response) => {
          response.writeHead(404).end();
        });
        return `ws://127.0.0.1:${await listen(server)}`;
      },
    });

    await expect(run(creation)).rejects.toMatchObject({
      name: "NotAllowedError",
      reason: "connection",
      message: "The tunnel answered HTTP 404.",
    });
    expect(proxy.connects).toHaveLength(1);
    expect(phone.commands).toEqual([]);
  });
});
