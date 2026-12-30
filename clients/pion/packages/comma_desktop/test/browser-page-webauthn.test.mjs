// node --test clients/pion/packages/comma_desktop/test/browser-page-webauthn.test.mjs
//
// The sidebar browser's WebAuthn guard (src/browser_page_webauthn.js) run as its web view runs it: the preload that
// passkey_host.pion's `browser_passkey_preload` makes, in a realm of its own with the host's `invarHost`, before the
// page's scripts. As the Electron app's preload/test/browser-page-webauthn.test.ts, its broker on Invar's bridge.
import assert from "node:assert/strict";
import { deepEqual as sameValues } from "node:assert";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { createContext, runInContext } from "node:vm";

const guard = readFileSync(new URL("../src/browser_page_webauthn.js", import.meta.url), "utf8");
const challenge = new Uint8Array(32);
const shortWait = { maxMs: 40, minMs: 20 };

// A spy that waits until its caller aborts it, as a web view's own request does with no authenticator to answer.
function nativeCall() {
  const calls = [];
  let next;
  const call = (options) => {
    calls.push(options);
    if (next) {
      const answer = next;
      next = undefined;
      return answer;
    }
    return new Promise((_resolve, reject) => {
      options?.signal?.addEventListener("abort", () => reject(options.signal.reason), { once: true });
    });
  };
  call.calls = calls;
  call.answerOnce = (value) => {
    next = Promise.resolve(value);
  };
  return call;
}

let fixedByte = 0;
function AttestationResponse() {}
function AssertionResponse() {}

// A tab's page with the host's bridge (`invarHost.post`, where `bridged`), the guard run as the preload is. `bridgeName`:
// "invarHost" (Invar's), "mbuiHost" (a host that gives only the old name) or "alias" (Invar's `invar_env.h`: `invarHost`
// with `mbuiHost` an accessor of it until the old name goes).
function page({ topFrame = true, systemDialog = false, bridged = true, bridgeName = "invarHost", secure = true } = {}) {
  const nativeGet = nativeCall();
  const nativeCreate = nativeCall();
  class FakeCredentialsContainer {
    create(options) {
      return nativeCreate(options);
    }
    get(options) {
      return nativeGet(options);
    }
  }
  const FakePublicKeyCredential = Object.assign(function PublicKeyCredential() {}, {
    getClientCapabilities: async () => ({
      conditionalCreate: true,
      conditionalGet: true,
      "extension:prf": true,
      hybridTransport: true,
      passkeyPlatformAuthenticator: true,
      userVerifyingPlatformAuthenticator: false,
    }),
    isConditionalMediationAvailable: async () => true,
    isUserVerifyingPlatformAuthenticatorAvailable: async () => false,
  });
  // The page's timeouts expire when the test says so.
  const timeouts = [];
  const FakeAbortSignal = {
    any: (signals) => AbortSignal.any(signals),
    timeout(delay) {
      const timeout = new AbortController();
      timeouts.push({ delay, expire: () => timeout.abort(new DOMException("signal timed out", "TimeoutError")) });
      return timeout.signal;
    },
  };
  const said = [];
  const listeners = {};
  const realm = {
    AbortController,
    AbortSignal: FakeAbortSignal,
    AuthenticatorAssertionResponse: AssertionResponse,
    AuthenticatorAttestationResponse: AttestationResponse,
    CredentialsContainer: FakeCredentialsContainer,
    DOMException,
    PublicKeyCredential: FakePublicKeyCredential,
    atob,
    btoa,
    crypto,
    location: { origin: "https://login.example.com" },
    structuredClone,
    addEventListener: (type, f) => {
      listeners[type] = f;
    },
  };
  // (a host's `post` may need its own `this`, as a method of the bridge)
  if (bridged) realm[bridgeName === "mbuiHost" ? "mbuiHost" : "invarHost"] = { said, post(text) { this.said.push(JSON.parse(String(text))); } };
  // (outside a secure context: no WebAuthn, no `crypto.randomUUID`)
  if (!secure) {
    delete realm.PublicKeyCredential;
    delete realm.CredentialsContainer;
    // (fixed bytes, other for each page)
    realm.crypto = {
      getRandomValues: (b) => {
        for (let i = 0; i < b.length; i++) b[i] = (fixedByte++ * 37 + 11) & 0xff;
        return b;
      },
    };
  }
  realm.window = realm;
  realm.self = realm;
  realm.top = topFrame ? realm : {};
  const context = createContext(realm);
  if (bridged && bridgeName === "alias") {
    runInContext(
      "Object.defineProperty(globalThis,'mbuiHost',{configurable:true,get(){return globalThis.invarHost},set(v){globalThis.invarHost=v}});",
      context
    );
  }
  // (as browser_passkey_preload: the guard called with the tab's waits, Windows' dialog or not)
  runInContext(`"use strict";(${guard}\n)(${JSON.stringify(shortWait)}, undefined, ${systemDialog}, window.invarHost || window.mbuiHost);\n`, context);
  return {
    broker: runInContext("globalThis.__commaPasskeys", context),
    credentialType: FakePublicKeyCredential,
    credentials: new FakeCredentialsContainer(),
    nativeCreate,
    nativeGet,
    timeouts,
    said,
    listeners,
  };
}

const base64Url = (text) => Buffer.from(text).toString("base64url");
const creation = {
  challenge,
  pubKeyCredParams: [{ alg: -7, type: "public-key" }],
  rp: { name: "Example" },
  user: { displayName: "Ada", id: new Uint8Array([1, 2]), name: "ada@example.com" },
};
// (a page's own WebAuthn `timeout` option: what it asks, never a wait of the test's)
const pageTimeout = (ms) => Object.fromEntries([["timeout", ms]]);
// (the page's realm makes its own objects: compared by their values, not their prototypes)
const rejectsWith = async (promise, name) => assert.equal((await promise.then(() => undefined, (e) => e))?.name, name);

test("says each document's beginning", async () => {
  const p = page();
  assert.equal(p.said.length, 1);
  assert.equal(p.said[0].type, "document");
  assert.match(p.said[0].document, /^[0-9a-f-]{36}$/u);
  // (shown again from the back-forward cache: said again)
  p.listeners.pageshow({ persisted: true });
  p.listeners.pageshow({ persisted: false });
  sameValues(p.said.map((e) => e.type), ["document", "document"]);
  assert.throws(() => {
    "use strict";
    p.broker.settle = () => {};
  });
});

test("speaks through the bridge by either name", () => {
  for (const bridgeName of ["invarHost", "mbuiHost", "alias"]) {
    const p = page({ bridgeName });
    sameValues(p.said.map((e) => e.type), ["document"], bridgeName);
    assert.notEqual(p.broker, undefined, bridgeName);
  }
});

test("reports only what a sidebar tab can do", async () => {
  const p = page({ bridged: false });
  assert.equal(await p.credentialType.isConditionalMediationAvailable(), false);
  sameValues(await p.credentialType.getClientCapabilities(), {
    conditionalCreate: false,
    conditionalGet: false,
    "extension:prf": true,
    hybridTransport: false,
    passkeyPlatformAuthenticator: false,
    userVerifyingPlatformAuthenticator: false,
  });
  assert.equal(p.broker, undefined);
  assert.equal((await page().credentialType.getClientCapabilities()).hybridTransport, true);
});

test("keeps autofill off the request slot so an explicit sign-in still runs", async () => {
  const p = page({ bridged: false });
  const autofill = new AbortController();
  const autofillRequest = p.credentials.get({ mediation: "conditional", publicKey: { challenge }, signal: autofill.signal });
  const signIn = p.credentials.get({ publicKey: { challenge } });
  assert.equal(p.nativeGet.calls.length, 1);
  p.timeouts[0].expire();
  await rejectsWith(signIn, "NotAllowedError");
  autofill.abort(new DOMException("Autofill ended.", "AbortError"));
  await rejectsWith(autofillRequest, "AbortError");
});

test("ends a request at once when only this computer or a phone could answer it, with no bridge", async () => {
  const p = page({ bridged: false });
  await rejectsWith(
    p.credentials.get({
      publicKey: { allowCredentials: [{ id: challenge, transports: ["internal", "hybrid"], type: "public-key" }], challenge },
    }),
    "NotAllowedError"
  );
  await rejectsWith(
    p.credentials.create({ publicKey: { ...creation, authenticatorSelection: { authenticatorAttachment: "platform" } } }),
    "NotAllowedError"
  );
  assert.equal(p.nativeGet.calls.length + p.nativeCreate.calls.length, 0);
});

test("ends a passkey asked for in passing at once, with no bridge", async () => {
  const p = page({ bridged: false });
  const asked = p.credentials.create({ mediation: "conditional", publicKey: creation });
  assert.equal(p.nativeCreate.calls.length, 0);
  await rejectsWith(asked, "NotAllowedError");
});

test("gives a security key a bounded wait and keeps the page's own abort reason", async () => {
  const p = page({ bridged: false });
  const key = p.credentials.get({
    publicKey: { allowCredentials: [{ id: challenge, transports: ["usb"], type: "public-key" }], challenge, ...pageTimeout(300000) },
  });
  sameValues(p.timeouts.map(({ delay }) => delay), [shortWait.maxMs]);
  const keySignal = p.nativeGet.calls[0].signal;
  p.timeouts[0].expire();
  assert.equal(keySignal.aborted, true);
  await rejectsWith(key, "NotAllowedError");
});

test("sends a request a phone can answer to the app, and returns the app's credential to that document alone", async () => {
  const p = page();
  const created = p.credentials.create({ publicKey: creation });
  const request = p.said[1];
  assert.equal(request.type, "request");
  assert.equal(request.origin, "https://login.example.com");
  assert.equal(request.id, 1);
  assert.equal(request.securityKey, true);
  assert.equal(request.document, p.said[0].document);
  sameValues(request.request, {
    kind: "create",
    options: {
      challenge: Buffer.from(challenge).toString("base64url"),
      rp: { name: "Example" },
      user: { id: "AQI", name: "ada@example.com", displayName: "Ada" },
      pubKeyCredParams: [{ alg: -7, type: "public-key" }],
    },
  });
  // (a second request while one runs, as in Chromium)
  await rejectsWith(p.credentials.get({ publicKey: { challenge } }), "NotAllowedError");
  // (another document's outcome, a wrong id, no outcome: nothing)
  p.broker.settle("another-document", 1, { error: { message: "x", name: "SecurityError" } });
  p.broker.settle(request.document, 2, { error: { message: "x", name: "SecurityError" } });
  p.broker.settle(request.document, 1, null);
  p.broker.settle(request.document, 1, {
    credential: {
      id: "AQID",
      authenticatorAttachment: "cross-platform",
      response: {
        clientDataJSON: base64Url("{}"),
        attestationObject: base64Url("attestation"),
        authenticatorData: base64Url("authenticator-data"),
        transports: ["hybrid", "internal"],
        publicKey: base64Url("spki"),
        publicKeyAlgorithm: -7,
      },
      clientExtensionResults: {},
    },
  });
  const credential = await created;
  assert.ok(credential instanceof p.credentialType);
  assert.ok(credential.response instanceof AttestationResponse);
  sameValues(new Uint8Array(credential.rawId), new Uint8Array([1, 2, 3]));
  sameValues(credential.response.getTransports(), ["hybrid", "internal"]);
  assert.equal(credential.toJSON().response.publicKeyAlgorithm, -7);
  // (the security key's native call let go once the phone answered; the app told nothing more)
  assert.equal(p.nativeCreate.calls[0].signal.aborted, true);
  sameValues(p.said.map((e) => e.type), ["document", "request"]);
});

test("an assertion and the app's error come back as a browser gives them", async () => {
  const p = page();
  const signed = p.credentials.get({ publicKey: { challenge, rpId: "example.com" } });
  const { document, id } = p.said[1];
  p.broker.settle(document, id, {
    credential: {
      id: "AQID",
      authenticatorAttachment: "cross-platform",
      response: {
        clientDataJSON: base64Url("{}"),
        authenticatorData: base64Url("a"),
        signature: base64Url("s"),
        userHandle: base64Url("u"),
      },
      clientExtensionResults: {},
    },
  });
  const assertion = await signed;
  assert.ok(assertion.response instanceof AssertionResponse);
  assert.equal(Buffer.from(assertion.response.userHandle).toString(), "u");
  const refused = p.credentials.get({ publicKey: { challenge, rpId: "evil.example" } });
  p.broker.settle(document, p.said[2].id, { error: { message: "The relying party id is invalid for this page.", name: "SecurityError" } });
  await rejectsWith(refused, "SecurityError");
});

test("tells the app when the page cancels, the wait ends or a security key answers first", async () => {
  const p = page();
  const ctl = new AbortController();
  const cancelled = p.credentials.get({ publicKey: { challenge }, signal: ctl.signal });
  ctl.abort(new DOMException("The page cancelled.", "AbortError"));
  await rejectsWith(cancelled, "AbortError");
  const timedOut = p.credentials.get({ publicKey: { challenge, ...pageTimeout(1) } });
  assert.equal(p.timeouts.at(-1).delay, 180000);
  p.timeouts.at(-1).expire();
  await rejectsWith(timedOut, "NotAllowedError");
  const fromKey = { id: "from-a-security-key" };
  p.nativeCreate.answerOnce(fromKey);
  assert.equal(await p.credentials.create({ publicKey: creation }), fromKey);
  sameValues(
    p.said.slice(1).map(({ id, type }) => `${type}:${id}`),
    ["request:1", "cancel:1", "request:2", "cancel:2", "request:3", "cancel:3"]
  );
});

test("leaves options with a non-buffer value, and options the app leaves to the browser, to the native call", async () => {
  const p = page();
  const options = { publicKey: { challenge: "not-a-buffer" } };
  void p.credentials.get(options);
  assert.equal(p.nativeGet.calls[0], options);
  assert.equal(p.said.length, 1);
  const q = page();
  const asked = { publicKey: { challenge } };
  const left = q.credentials.get(asked);
  q.nativeGet.answerOnce("native");
  q.broker.settle(q.said[1].document, q.said[1].id, { native: true });
  assert.equal(await left, "native");
  assert.equal(q.nativeGet.calls.at(-1), asked);
});

test("keeps an iframe on the security key path, even with the host's bridge", async () => {
  const p = page({ topFrame: false });
  assert.equal(p.broker, undefined);
  sameValues(p.said, []);
  assert.equal((await p.credentialType.getClientCapabilities()).hybridTransport, false);
  await rejectsWith(
    p.credentials.get({ publicKey: { allowCredentials: [{ id: challenge, transports: ["hybrid"], type: "public-key" }], challenge } }),
    "NotAllowedError"
  );
});

test("on Windows leaves passkey requests to Windows' dialog and holds back only autofill", async () => {
  const p = page({ systemDialog: true, bridged: false });
  assert.equal(await p.credentialType.isConditionalMediationAvailable(), false);
  const caps = await p.credentialType.getClientCapabilities();
  assert.equal(caps.conditionalGet, false);
  assert.equal(caps.hybridTransport, true);
  assert.equal(p.broker, undefined);
  const autofill = new AbortController();
  const autofillRequest = p.credentials.get({ mediation: "conditional", publicKey: { challenge }, signal: autofill.signal });
  assert.equal(p.nativeGet.calls.length, 0);
  const ctl = new AbortController();
  void p.credentials.get({ publicKey: { challenge }, signal: ctl.signal }).catch(() => {});
  assert.equal(p.nativeGet.calls[0].signal, ctl.signal);
  sameValues(p.timeouts, []);
  autofill.abort(new DOMException("Autofill ended.", "AbortError"));
  await rejectsWith(autofillRequest, "AbortError");
  ctl.abort();
});

test("leaves password and other non-WebAuthn requests unchanged", async () => {
  const p = page();
  p.nativeGet.answerOnce(null);
  const options = { password: true };
  assert.equal(await p.credentials.get(options), null);
  assert.equal(p.nativeGet.calls[0], options);
});

test("a page with no WebAuthn and no randomUUID (not secure) still takes the bridge and says it began, a UUID v4", () => {
  const p = page({ secure: false });
  assert.equal(p.said.length, 1);
  assert.equal(p.said[0].type, "document");
  assert.match(p.said[0].document, /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/u);
  assert.notEqual(page({ secure: false }).said[0].document, p.said[0].document);
});

test("leaving for the back-forward cache ends the request in flight, so the page shown again can ask at once", async () => {
  const p = page();
  const first = p.credentials.create({ publicKey: creation });
  const keySignal = p.nativeCreate.calls[0].signal;
  p.listeners.pagehide({ persisted: true });
  await rejectsWith(first, "NotAllowedError");
  assert.equal(keySignal.aborted, true);
  p.listeners.pageshow({ persisted: true });
  const again = p.credentials.get({ publicKey: { challenge } });
  const asked = p.said.at(-1);
  assert.equal(asked.type, "request");
  assert.equal(asked.id, 2);
  sameValues(p.said.map(({ type }) => type), ["document", "request", "cancel", "document", "request"]);
  p.broker.settle(asked.document, asked.id, { error: { message: "x", name: "NotAllowedError" } });
  await rejectsWith(again, "NotAllowedError");
});

test("a page the host does not proxy passkeys for goes on with the security key alone, what it had asked too", async () => {
  const p = page();
  assert.equal((await p.credentialType.getClientCapabilities()).hybridTransport, true);
  const asked = p.credentials.create({ publicKey: creation });
  const phoneOnly = { publicKey: { challenge, allowCredentials: [{ id: new Uint8Array([1]), type: "public-key", transports: ["hybrid"] }] } };
  const document = p.said[0].document;
  sameValues(p.said.map(({ type }) => type), ["document", "request"]);
  // (another document's word, run here)
  p.broker.unserved("another");
  assert.equal(p.nativeCreate.calls.length, 1);
  p.broker.unserved(document);
  assert.equal(p.nativeCreate.calls[0].signal.aborted, true);
  assert.equal(p.nativeCreate.calls.length, 2);
  assert.equal(p.nativeCreate.calls[1].signal.aborted, false);
  // (its wait the security key's, not the phone's)
  p.timeouts.at(-1).expire();
  await rejectsWith(asked, "NotAllowedError");
  assert.equal((await p.credentialType.getClientCapabilities()).hybridTransport, false);
  await rejectsWith(p.credentials.get(phoneOnly), "NotAllowedError");
  sameValues(p.said.map(({ type }) => type), ["document", "request"]);
});
