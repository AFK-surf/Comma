// The sidebar browser's WebAuthn guard, run at the start of every document of a tab and of its frames before any script
// of the page's own (`NativeView::browser`'s `preload`, passkey_host.pion's `browser_passkey_preload`): the Electron
// app's `preload/browser-page-webauthn.ts`, its broker on Invar's bridge instead of Main's polling.
//
// A system web view has no WebAuthn account picker, phone sign-in or platform authenticator here, yet it may tell the
// page that it has, and it may never end a request at its timeout. The guard reports only what the tab can do and ends
// each passkey request, so the site offers its other sign-in methods; a USB security key, the one authenticator that can
// answer, keeps working. On Windows (`systemDialog`) each request goes to Windows' own dialog, autofill aside.
//
// In the top frame, where the app gave the tab a `bridge` it is to use (browser_page_once.js), a request
// a phone can answer goes to the app: `{"type":"request"}`, `{"type":"cancel"}` and, as each document begins,
// `{"type":"document"}`, every one under this document's own random id. The app takes the origin and the frame from the
// web view, never from these words, builds clientDataJSON itself and hands the outcome back to this document alone
// (`__commaPasskeys.settle`). A page that posts itself only reaches its own requests. A page the app shows no phone
// dialog for (a popup's) is told so (`__commaPasskeys.unserved`): what it asked goes on as with no bridge.
function installBrowserPageWebAuthnGuard(wait, phoneWait, systemDialog, bridge) {
  wait = wait || { maxMs: 30000, minMs: 10000 };
  phoneWait = phoneWait || { maxMs: 600000, minMs: 180000 };
  const credentialType = globalThis.PublicKeyCredential;
  const container = globalThis.CredentialsContainer && globalThis.CredentialsContainer.prototype;
  const say =
    top === window && bridge && typeof bridge.post === "function"
      ? (words) => {
          bridge.post(words);
        }
      : undefined;

  // The broker: only the top frame's, and only where the app gave a bridge. What it uses is kept before the page's
  // scripts can change it. Each document says it began even where it has no WebAuthn (a page that is not secure), so
  // that the app ends what the document before it asked.
  const stringify = JSON.stringify;
  const documentId = (() => {
    const crypto = globalThis.crypto;
    if (crypto && typeof crypto.randomUUID === "function") return crypto.randomUUID();
    // (no randomUUID outside a secure context: a version 4 UUID of the same random source)
    const b = crypto.getRandomValues(new Uint8Array(16));
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    const hex = Array.from(b, (x) => x.toString(16).padStart(2, "0")).join("");
    return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20)}`;
  })();
  // (each request in flight: its settle, and its end as the page leaves)
  const settlers = new Map();
  // (whether the app answers this page: until it says it does not, as of a popup's page)
  let served = say !== undefined;
  let lastId = 0;
  const post = (event) => {
    try {
      say(stringify(event));
    } catch {}
  };
  // (the page left for the back-forward cache, or shown again from it: what it asked ends, as the app ended it)
  const endAll = () => {
    for (const settler of Array.from(settlers.values())) settler.end();
  };
  if (say) {
    Object.defineProperty(window, "__commaPasskeys", {
      value: Object.freeze({
        settle: (document, id, outcome) => {
          if (document !== documentId || typeof id !== "number" || !outcome || typeof outcome !== "object") return;
          const settler = settlers.get(id);
          settlers.delete(id);
          if (settler) settler.settle(outcome);
        },
        unserved: (document) => {
          if (document !== documentId) return;
          served = false;
          for (const settler of Array.from(settlers.values())) settler.settle({ unserved: true });
        },
      }),
    });
    post({ type: "document", document: documentId });
    globalThis.addEventListener("pagehide", endAll);
    globalThis.addEventListener("pageshow", (event) => {
      if (!event.persisted) return;
      endAll();
      post({ type: "document", document: documentId });
    });
  }
  if (!credentialType || !container) return;

  if (systemDialog) {
    const holdAutofill = (target) =>
      new Proxy(target, {
        apply(native, thisArg, args) {
          const options = args[0];
          const signal = (options && options.signal) || undefined;
          if (!options || !options.publicKey || options.mediation !== "conditional" || (signal && signal.aborted)) {
            return Reflect.apply(native, thisArg, args);
          }
          return new Promise((_resolve, reject) => {
            if (signal) signal.addEventListener("abort", () => reject(signal.reason), { once: true });
          });
        },
      });
    if (typeof credentialType.isConditionalMediationAvailable === "function") {
      credentialType.isConditionalMediationAvailable = new Proxy(credentialType.isConditionalMediationAvailable, {
        apply: () => Promise.resolve(false),
      });
    }
    const systemCapabilities = credentialType.getClientCapabilities;
    if (typeof systemCapabilities === "function") {
      credentialType.getClientCapabilities = new Proxy(systemCapabilities, {
        apply: async (target, thisArg, args) => ({
          ...(await Reflect.apply(target, thisArg, args)),
          conditionalCreate: false,
          conditionalGet: false,
        }),
      });
    }
    container.get = holdAutofill(container.get);
    container.create = holdAutofill(container.create);
    return;
  }

  // Chromium rejects a request that timed out or that the user dismissed with this error, and sites treat it as "show
  // the other sign-in methods".
  const notAllowed = () =>
    new DOMException(
      "The operation either timed out or was not allowed. See: https://www.w3.org/TR/webauthn-2/#sctn-privacy-considerations-client.",
      "NotAllowedError"
    );
  // A Proxy keeps the native name, length and toString of a replaced method.
  const intercept = (native, apply) => new Proxy(native, { apply });
  const clampWait = (timeout, limits) =>
    Math.min(Math.max(Number(timeout) || limits.maxMs, limits.minMs), limits.maxMs);

  const phoneAvailable = () => served;

  const platformAuthenticatorAvailable = () =>
    Reflect.apply(credentialType.isUserVerifyingPlatformAuthenticatorAvailable, credentialType, []);
  if (typeof credentialType.isConditionalMediationAvailable === "function") {
    credentialType.isConditionalMediationAvailable = intercept(credentialType.isConditionalMediationAvailable, () =>
      Promise.resolve(false)
    );
  }
  const nativeCapabilities = credentialType.getClientCapabilities;
  if (typeof nativeCapabilities === "function") {
    credentialType.getClientCapabilities = intercept(nativeCapabilities, async (target, thisArg, args) => {
      const [capabilities, platform] = await Promise.all([
        Reflect.apply(target, thisArg, args),
        platformAuthenticatorAvailable(),
      ]);
      return {
        ...capabilities,
        conditionalCreate: false,
        conditionalGet: false,
        hybridTransport: phoneAvailable(),
        passkeyPlatformAuthenticator: platform,
        userVerifyingPlatformAuthenticator: platform,
      };
    });
  }

  // A USB security key can answer unless the credential is bound to this computer or to a phone (transports
  // "internal", "hybrid" or its older name "cable").
  const securityKeyCanAnswer = (kind, publicKey) => {
    if (kind === "create") {
      return !publicKey.authenticatorSelection || publicKey.authenticatorSelection.authenticatorAttachment !== "platform";
    }
    const allowed = publicKey.allowCredentials;
    return (
      !allowed ||
      !allowed.length ||
      allowed.some((credential) => !credential.transports || !credential.transports.length || credential.transports.includes("usb"))
    );
  };
  // A phone can answer unless the credential is bound to this computer or to a security key.
  const phoneCanAnswer = (kind, publicKey) => {
    if (kind === "create") {
      return !publicKey.authenticatorSelection || publicKey.authenticatorSelection.authenticatorAttachment !== "platform";
    }
    const allowed = publicKey.allowCredentials;
    return (
      !allowed ||
      !allowed.length ||
      allowed.some(
        (credential) =>
          !credential.transports ||
          !credential.transports.length ||
          // "cable" is the older name of "hybrid"; Chromium reads both as hybrid.
          credential.transports.some((transport) => transport === "hybrid" || transport === "cable")
      )
    );
  };

  const toBase64Url = (source) => {
    const tag = Object.prototype.toString.call(source);
    if (!ArrayBuffer.isView(source) && tag !== "[object ArrayBuffer]" && tag !== "[object SharedArrayBuffer]") {
      // The native call then reports the TypeError.
      throw new TypeError("Expected a BufferSource.");
    }
    const bytes = ArrayBuffer.isView(source)
      ? new Uint8Array(source.buffer, source.byteOffset, source.byteLength)
      : new Uint8Array(source);
    let binary = "";
    for (const byte of bytes) binary += String.fromCharCode(byte);
    return btoa(binary).replaceAll("+", "-").replaceAll("/", "_").replace(/=+$/u, "");
  };
  const fromBase64Url = (value) =>
    Uint8Array.from(atob(value.replaceAll("-", "+").replaceAll("_", "/")), (character) => character.charCodeAt(0)).buffer;
  const descriptors = (list) =>
    Array.from(list, (credential) => ({
      id: toBase64Url(credential.id),
      ...(credential.transports ? { transports: Array.from(credential.transports, String) } : {}),
    }));
  // The options as JSON, as the app reads them. Throws for options that the native call rejects with a TypeError.
  const serialize = (kind, options) => {
    if (kind === "create") {
      const selection = options.authenticatorSelection;
      return {
        kind,
        options: {
          challenge: toBase64Url(options.challenge),
          rp: {
            ...(options.rp.id === undefined ? {} : { id: String(options.rp.id) }),
            name: String(options.rp.name),
          },
          user: {
            id: toBase64Url(options.user.id),
            name: String(options.user.name),
            ...(options.user.displayName === undefined ? {} : { displayName: String(options.user.displayName) }),
          },
          pubKeyCredParams: Array.from(options.pubKeyCredParams, (parameter) => ({
            alg: Number(parameter.alg),
            type: String(parameter.type),
          })),
          ...(options.excludeCredentials ? { excludeCredentials: descriptors(options.excludeCredentials) } : {}),
          ...(selection
            ? {
                authenticatorSelection: {
                  ...(selection.residentKey === undefined ? {} : { residentKey: String(selection.residentKey) }),
                  ...(selection.requireResidentKey === undefined
                    ? {}
                    : { requireResidentKey: Boolean(selection.requireResidentKey) }),
                  ...(selection.userVerification === undefined
                    ? {}
                    : { userVerification: String(selection.userVerification) }),
                },
              }
            : {}),
          ...(options.attestation === undefined ? {} : { attestation: String(options.attestation) }),
          ...(options.extensions && options.extensions.credProps ? { extensions: { credProps: true } } : {}),
        },
      };
    }
    return {
      kind,
      options: {
        challenge: toBase64Url(options.challenge),
        ...(options.rpId === undefined ? {} : { rpId: String(options.rpId) }),
        ...(options.allowCredentials ? { allowCredentials: descriptors(options.allowCredentials) } : {}),
        ...(options.userVerification === undefined ? {} : { userVerification: String(options.userVerification) }),
      },
    };
  };

  // Builds the `PublicKeyCredential` the page receives. Own properties stand in for the native getters, so
  // `instanceof` and `toJSON()` work as usual.
  const define = (target, values) => {
    for (const [key, value] of Object.entries(values)) {
      Object.defineProperty(target, key, { enumerable: true, value });
    }
    return target;
  };
  const credentialFrom = (json) => {
    const response = json.response;
    const attestation = response.attestationObject !== undefined;
    const responseJson = {
      clientDataJSON: response.clientDataJSON,
      authenticatorData: response.authenticatorData,
      ...(attestation
        ? {
            attestationObject: response.attestationObject,
            transports: response.transports || [],
            ...(response.publicKey ? { publicKey: response.publicKey } : {}),
            ...(response.publicKeyAlgorithm === undefined ? {} : { publicKeyAlgorithm: response.publicKeyAlgorithm }),
          }
        : {
            signature: response.signature,
            ...(response.userHandle ? { userHandle: response.userHandle } : {}),
          }),
    };
    const clientDataJSON = fromBase64Url(response.clientDataJSON);
    const nativeResponse = attestation
      ? define(Object.create(globalThis.AuthenticatorAttestationResponse.prototype), {
          clientDataJSON,
          attestationObject: fromBase64Url(response.attestationObject),
          getAuthenticatorData: () => fromBase64Url(response.authenticatorData),
          getPublicKey: () => (response.publicKey ? fromBase64Url(response.publicKey) : null),
          getPublicKeyAlgorithm: () => response.publicKeyAlgorithm,
          getTransports: () => [...(response.transports || [])],
        })
      : define(Object.create(globalThis.AuthenticatorAssertionResponse.prototype), {
          clientDataJSON,
          authenticatorData: fromBase64Url(response.authenticatorData),
          signature: fromBase64Url(response.signature),
          userHandle: response.userHandle ? fromBase64Url(response.userHandle) : null,
        });
    return define(Object.create(credentialType.prototype), {
      id: json.id,
      rawId: fromBase64Url(json.id),
      type: "public-key",
      authenticatorAttachment: json.authenticatorAttachment,
      response: nativeResponse,
      getClientExtensionResults: () => structuredClone(json.clientExtensionResults),
      toJSON: () =>
        structuredClone({
          id: json.id,
          rawId: json.id,
          type: "public-key",
          authenticatorAttachment: json.authenticatorAttachment,
          response: responseJson,
          clientExtensionResults: json.clientExtensionResults,
        }),
    });
  };

  // Without the app: the security key's path alone.
  const onComputer = (kind, target, thisArg, options, publicKey) => {
    if (options.mediation === "conditional" || !securityKeyCanAnswer(kind, publicKey)) {
      return Promise.reject(notAllowed());
    }
    // Nothing on screen tells the user that the tab waits for a security key, so the wait stays short. It is still
    // long enough to insert and touch a key.
    const pageSignal = options.signal || undefined;
    const deadline = AbortSignal.timeout(clampWait(publicKey.timeout, wait));
    const signal = pageSignal ? AbortSignal.any([pageSignal, deadline]) : deadline;
    return Reflect.apply(target, thisArg, [{ ...options, signal }]).catch((error) => {
      if (deadline.aborted && !(pageSignal && pageSignal.aborted)) throw notAllowed();
      throw error;
    });
  };

  // The app shows a QR code for a phone. A security key can answer at the same time through the native call; the first
  // answer wins.
  const viaPhone = (kind, target, thisArg, args, options, publicKey, request) => {
    if (settlers.size > 0) {
      return Promise.reject(new DOMException("A request is already pending.", "NotAllowedError"));
    }
    const id = ++lastId;
    const pageSignal = options.signal || undefined;
    const securityKey = securityKeyCanAnswer(kind, publicKey);
    const native = new AbortController();
    const deadline = AbortSignal.timeout(clampWait(publicKey.timeout, phoneWait));
    return new Promise((resolve, reject) => {
      let done = false;
      const finish = (end, cancelInApp) => {
        if (done) return;
        done = true;
        settlers.delete(id);
        native.abort();
        if (pageSignal) pageSignal.removeEventListener("abort", onAbort);
        deadline.removeEventListener("abort", onTimeout);
        if (cancelInApp) post({ type: "cancel", document: documentId, id });
        end();
      };
      const onAbort = () => finish(() => reject(pageSignal.reason), true);
      const onTimeout = () => finish(() => reject(notAllowed()), true);
      if (pageSignal) pageSignal.addEventListener("abort", onAbort, { once: true });
      deadline.addEventListener("abort", onTimeout, { once: true });
      settlers.set(id, {
        end: () => finish(() => reject(notAllowed()), true),
        settle: (outcome) =>
          finish(() => {
            if ("credential" in outcome) {
              try {
                resolve(credentialFrom(outcome.credential));
              } catch {
                reject(notAllowed());
              }
            } else if (outcome.native === true) {
              // (options the app leaves to the browser: the native call answers them as the page asked)
              Promise.resolve(Reflect.apply(target, thisArg, args)).then(resolve, reject);
            } else if (outcome.unserved === true) {
              resolve(onComputer(kind, target, thisArg, options, publicKey));
            } else {
              const error = outcome.error || {};
              reject(new DOMException(String(error.message), String(error.name)));
            }
          }, false),
      });
      post({
        type: "request",
        document: documentId,
        origin: globalThis.location.origin,
        id,
        request,
        securityKey,
      });
      if (!securityKey) return;
      Reflect.apply(target, thisArg, [{ ...options, signal: native.signal }]).then(
        (credential) => finish(() => resolve(credential), true),
        (error) => {
          // A key that already holds a passkey for this account answers so.
          if (error && error.name === "InvalidStateError") finish(() => reject(error), true);
        }
      );
    });
  };

  const guard = (kind) =>
    intercept(container[kind], (target, thisArg, args) => {
      const options = args[0];
      const publicKey = options && options.publicKey;
      const pageSignal = (options && options.signal) || undefined;
      if (!options || !publicKey || (pageSignal && pageSignal.aborted)) {
        return Reflect.apply(target, thisArg, args);
      }
      if (kind === "get" && options.mediation === "conditional") {
        // Autofill needs an account list that this tab cannot show. Stay pending, as for a user who picks no account,
        // without taking the single request slot that an explicit passkey sign-in needs.
        return new Promise((_resolve, reject) => {
          if (pageSignal) pageSignal.addEventListener("abort", () => reject(pageSignal.reason), { once: true });
        });
      }
      if (
        phoneAvailable() &&
        options.mediation !== "conditional" &&
        options.mediation !== "silent" &&
        phoneCanAnswer(kind, publicKey)
      ) {
        let request;
        try {
          request = serialize(kind, publicKey);
        } catch {
          // The native call reports the invalid options.
          return Reflect.apply(target, thisArg, args);
        }
        return viaPhone(kind, target, thisArg, args, options, publicKey, request);
      }
      return onComputer(kind, target, thisArg, options, publicKey);
    });
  container.get = guard("get");
  container.create = guard("create");
}
