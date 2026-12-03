import type { CftPersonalLink } from "@comma/core/contract";
import type { useCall } from "@comma/core-client";

const pendingKey = "comma.cft-link";
export const cftLinkSettingsPath = "/#/settings?category=task-requests";

let returned: { grant: string; verifier: string } | undefined;
let result: Promise<{ link: CftPersonalLink }> | undefined;

export function adoptCftLinkReturn(location: Location, history: History) {
  if (location.pathname !== "/" || !location.hash.startsWith("#grant=")) return;

  const fragment = new URLSearchParams(location.hash.slice(1));
  history.replaceState(history.state, "", cftLinkSettingsPath);

  const grant = fragment.get("grant");
  const state = fragment.get("state");
  const pending = sessionStorage.getItem(pendingKey);
  if (!grant || !state || !/^[a-f0-9]{32}$/.test(state) || !pending) return;
  const [expected, verifier] = pending.split(":");
  if (state !== expected || !verifier) return;
  sessionStorage.removeItem(pendingKey);
  returned = { grant, verifier };
}

export function completeCftLink(call: ReturnType<typeof useCall>) {
  if (returned) {
    const params = returned;
    returned = undefined;
    result = call("taskRequests.completeCftLink", params);
  }
  return result;
}

export function takeCftLinkResult(value: NonNullable<typeof result>) {
  if (result !== value) return false;
  result = undefined;
  return true;
}

function base64url(bytes: Uint8Array) {
  return btoa(String.fromCharCode(...bytes))
    .replaceAll("+", "-")
    .replaceAll("/", "_")
    .replace(/=+$/, "");
}

export async function startCftLink(
  call: ReturnType<typeof useCall>,
  teamsOrigin: string
) {
  const verifier = base64url(crypto.getRandomValues(new Uint8Array(32)));
  const state = Array.from(crypto.getRandomValues(new Uint8Array(16)), (byte) =>
    byte.toString(16).padStart(2, "0")
  ).join("");
  const digest = await crypto.subtle.digest(
    "SHA-256",
    new TextEncoder().encode(verifier)
  );
  const { request } = await call("taskRequests.startCftLink", {
    challenge: base64url(new Uint8Array(digest)),
  });
  sessionStorage.setItem(pendingKey, `${state}:${verifier}`);
  const destination = new URL("/personal-link", teamsOrigin);
  destination.search = new URLSearchParams({ request, state }).toString();
  location.assign(destination);
}
