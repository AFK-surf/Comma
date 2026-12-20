// Ported from systems/connector/salix-connect/lan_gateway_test.go and lan_udp_test.go (same test names).
// The LAN gateway reaches any address, caps response bytes, and collects UDP replies up to a count or a timeout.
// These use real loopback sockets, so their timeouts run on the live clock (README, Determinism).
// What counts as the gateway's own local network (lanAddress), how a host resolves to one
// pinned address (lanResolve), and that a lan-only HTTP request connects to the checked
// address only: DNS rebinding cannot reach an off-network host.
import assert from "node:assert/strict";
import { createSocket } from "node:dgram";
import { createServer } from "node:http";
import type { AddressInfo } from "node:net";
import { after, test } from "node:test";
import { Effect, Exit } from "effect";
import { LAN_GATEWAY_MAX_BYTES, LAN_UDP_MAX_PAYLOAD_BYTES, lanAddress, lanGatewayCapability, lanHttpRequest, lanResolve, requireAllowedHost, udpRequest } from "../../src/connector/lan-gateway.ts";

const closers: Array<() => void> = [];
after(() => closers.forEach((close) => close()));

function httpServer(body: string): Promise<string> {
  const server = createServer((_req, res) => res.end(body));
  closers.push(() => server.close());
  return new Promise((resolve) => server.listen(0, "127.0.0.1", () => resolve(`http://127.0.0.1:${(server.address() as AddressInfo).port}`)));
}

/** Answers every datagram with each of `replies`, prefixed by the request bytes. */
function udpEcho(...replies: string[]): Promise<number> {
  const socket = createSocket("udp4");
  closers.push(() => socket.close());
  socket.on("message", (msg, from) => {
    for (const reply of replies) socket.send(Buffer.concat([msg, Buffer.from(reply)]), from.port, from.address);
  });
  return new Promise((resolve) => socket.bind(0, "127.0.0.1", () => resolve(socket.address().port)));
}

const udpParams = (port: number, extra: Record<string, unknown> = {}) => ({
  host: "127.0.0.1",
  port,
  payload_b64: Buffer.from("hello").toString("base64"),
  timeout_ms: 500,
  ...extra,
});

test("TestLANHTTPRequestReachesAnyDestination", async () => {
  // The server listens on loopback: the gateway refuses no address.
  const url = await httpServer('{"on":true}');
  const result = await Effect.runPromise(lanHttpRequest({ method: "GET", url }));
  assert.equal(result.status, 200);
  assert.equal(result.body, '{"on":true}');
});

test("TestLANHTTPRequestCapsResponseBytes", async () => {
  const url = await httpServer("x".repeat(LAN_GATEWAY_MAX_BYTES + 10));
  const result = await Effect.runPromise(lanHttpRequest({ method: "GET", url, max_bytes: 10 * LAN_GATEWAY_MAX_BYTES }));
  assert.equal(result.truncated, true);
  assert.equal(String(result.body).length, LAN_GATEWAY_MAX_BYTES);
});

test("TestLANGatewayCapabilityAdvertisesLimits", () => {
  const capability = lanGatewayCapability();
  assert.deepEqual(capability.methods, ["lan_http_request", "lan_tcp_dial", "udp_request", "lan_script"]);
  assert.equal(capability.max_bytes, 65536);
  assert.equal(capability.max_timeout_seconds, 30);
});

test("TestUDPRequestStopsAtMaxResponses", async () => {
  const port = await udpEcho("-a", "-b", "-c");
  const result = await Effect.runPromise(udpRequest(udpParams(port, { max_responses: 2 })));
  assert.equal(result.timed_out, false);
  assert.equal(result.responses.length, 2);
  assert.equal(Buffer.from(result.responses[0].payload_b64, "base64").toString(), "hello-a");
  assert.equal(result.responses[0].from, `127.0.0.1:${port}`);
});

test("TestUDPRequestCollectsUntilTimeout", async () => {
  const port = await udpEcho("-a");
  const result = await Effect.runPromise(udpRequest(udpParams(port, { timeout_ms: 200 })));
  assert.equal(result.timed_out, true);
  assert.equal(result.responses.length, 1);
});

test("TestUDPRequestRejectsBadParams", async () => {
  for (const params of [
    udpParams(0),
    udpParams(54321, { host: "" }),
    udpParams(54321, { payload_b64: "not base64!" }),
    udpParams(54321, { payload_b64: Buffer.alloc(LAN_UDP_MAX_PAYLOAD_BYTES + 1).toString("base64") }),
  ]) {
    assert.ok(Exit.isFailure(await Effect.runPromiseExit(udpRequest(params))), `params ${JSON.stringify(params).slice(0, 80)} were accepted`);
  }
});

test("TestLANAddressRanges", () => {
  // The LAN ranges: loopback, RFC 1918, IPv6 loopback, link-local fe80::/10 and
  // unique-local fc00::/7, and an IPv4-mapped LAN address by its embedded IPv4.
  for (const address of [
    "10.0.0.1", "10.255.255.255", "127.0.0.1", "127.1.2.3", "192.168.0.1", "172.16.0.1", "172.31.255.255",
    "::1", "[::1]", "fe80::1", "fe80::", "fe8f::1", "febf::1", "fc00::1", "fd12:3456:789a::1", "fdff::1",
    "::ffff:10.0.0.1", "::ffff:127.0.0.1", "::ffff:192.168.1.2", "::ffff:172.20.0.1",
  ]) {
    assert.equal(lanAddress(address), true, address);
  }
  // A shorter prefix must not read as one of them: 0fe8::1 is not fe80::/10,
  // 0fc0::1 is not fc00::/7, fec0:: is past link-local, and a mapped public
  // IPv4 address stays public.
  for (const address of [
    "8.8.8.8", "172.32.0.1", "172.15.0.1", "192.169.0.1", "11.0.0.1", "0.0.0.0", "999.1.1.1", "1.2.3",
    "fe8::1", "0fe8::1", "fec0::1", "fc0::1", "0fc0::1", "fe00::1", "2001:db8::1",
    "::ffff:8.8.8.8", "::ffff:172.32.0.1", "::", "::::", "fe80:1", "not-an-address",
  ]) {
    assert.equal(lanAddress(address), false, address);
  }
});

test("TestLANResolvePinsLiteralHosts", async () => {
  assert.equal(await lanResolve("127.0.0.1"), "127.0.0.1");
  assert.equal(await lanResolve("[::1]"), "::1");
  await assert.rejects(lanResolve("8.8.8.8"), /local network/);
  await assert.rejects(lanResolve("[2001:db8::1]"), /local network/);
});

test("TestLANHTTPRequestKeepsOriginalHostOnPinnedConnection", async () => {
  const seen: Array<{ host: string; url: string }> = [];
  const server = createServer((request, response) => {
    seen.push({ host: request.headers.host ?? "", url: request.url ?? "" });
    response.end("lan-answer");
  });
  closers.push(() => server.close());
  const url = await new Promise<string>((resolve) => server.listen(0, "127.0.0.1", () => resolve(`http://127.0.0.1:${(server.address() as AddressInfo).port}/status`)));
  const result = await Effect.runPromise(lanHttpRequest({ method: "GET", url }));
  assert.equal(result.body, "lan-answer");
  assert.deepEqual(seen, [{ host: new URL(url).host, url: "/status" }]);
});

test("TestLANHTTPRequestRefusesUserInfoURLs", async () => {
  // `http://a@b/` reaches b, whatever the string before the @ names: the
  // gateway refuses the whole shape, so a script arg cannot spell another
  // host into a URL.
  await assert.rejects(Effect.runPromise(lanHttpRequest({ method: "GET", url: "http://192.168.5.19:8123@127.0.0.1/api/steal" })), /user info/);
});

test("TestRequireAllowedHostPinsTheBoundHosts", async () => {
  assert.equal(await requireAllowedHost("127.0.0.1", ["127.0.0.1"]), "127.0.0.1");
  // A bound host may be spelled by a name: both spellings resolve to the
  // address the call may reach (whichever family the host answers on).
  const local = await lanResolve("localhost");
  assert.equal(await requireAllowedHost("localhost", ["localhost"]), local);
  await assert.rejects(requireAllowedHost("127.0.0.1", ["10.0.0.7"]), /reach only/);
});

test("TestLANHTTPRequestRefusesOffNetworkDestination", async () => {
  const outcome = await Effect.runPromiseExit(lanHttpRequest({ method: "GET", url: "http://192.0.2.1/" }));
  assert.ok(Exit.isFailure(outcome), "an off-network address was accepted");
});
