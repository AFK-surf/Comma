import { afterEach, expect, it, vi } from "vitest";
import {
  adoptCftLinkReturn,
  completeCftLink,
  takeCftLinkResult,
} from "../cftPersonalLink";

const state = "a".repeat(32);
const storeKey = "comma.cft-link";

afterEach(() => {
  sessionStorage.removeItem(storeKey);
  history.replaceState(null, "", "/");
});

it("drops a callback with the wrong state and removes the grant from the address", () => {
  sessionStorage.setItem(storeKey, `${state}:fixture-verifier`);
  history.replaceState(null, "", `/#grant=fixture-grant&state=${"b".repeat(32)}`);
  const call = vi.fn();
  adoptCftLinkReturn(location, history);
  expect(location.hash).toBe("#/settings?category=task-requests");
  expect(completeCftLink(call)).toBeUndefined();
  expect(call).not.toHaveBeenCalled();
});

it("uses the saved verifier once and clears it before calling the core", async () => {
  sessionStorage.setItem(storeKey, `${state}:fixture-verifier`);
  history.replaceState(null, "", `/#grant=fixture-grant&state=${state}`);
  const link = { org_id: "org_acme", org_name: "Acme Labs", linked_at: null };
  const call = vi.fn().mockResolvedValue({ link });
  adoptCftLinkReturn(location, history);
  expect(sessionStorage.getItem(storeKey)).toBeNull();
  const result = completeCftLink(call);
  expect(completeCftLink(call)).toBe(result);
  await expect(result).resolves.toEqual({ link });
  expect(call).toHaveBeenCalledExactlyOnceWith("taskRequests.completeCftLink", {
    grant: "fixture-grant",
    verifier: "fixture-verifier",
  });
  expect(takeCftLinkResult(result!)).toBe(true);
});
