import { getWorkspaceCapabilities } from "@comma/core/contract";
import { describe, expect, it } from "vitest";

describe("Workspace capabilities", () => {
  it("keeps personal features in standard and guest workspaces", () => {
    for (const kind of ["standard", "guest"]) {
      const grants = getWorkspaceCapabilities({ kind });
      expect(grants.has("voice")).toBe(true);
      expect(grants.has("personalChannels")).toBe(true);
      expect(grants.has("personalBilling")).toBe(true);
      expect(grants.has("personalLlmAccounts")).toBe(true);
      expect(grants.has("personalRecommendations")).toBe(true);
      expect(grants.has("publicShares")).toBe(true);
      expect(grants.has("localComputers")).toBe(true);
      expect(grants.has("autoRecoverWorkspace")).toBe(true);
      expect(grants.has("orgSettings")).toBe(false);
      expect(grants.has("orgPeople")).toBe(false);
      expect(grants.has("orgPlugins")).toBe(false);
      expect(grants.has("isolatedBrowser")).toBe(false);
    }
  });

  it("keeps organization features, briefing recommendations, and a dedicated browser partition in team workspaces", () => {
    expect([...getWorkspaceCapabilities({ kind: "team" })].toSorted()).toEqual([
      "cftSwarmRequests",
      "isolatedBrowser",
      "localComputers",
      "orgPeople",
      "orgPlugins",
      "orgSettings",
      "personalRecommendations",
    ]);
  });

  it("keeps local Drive and legacy location sharing on personal standard workspaces", () => {
    const standard = getWorkspaceCapabilities({ kind: "standard" });
    const guest = getWorkspaceCapabilities({ kind: "guest" });
    for (const capability of [
      "localDrive",
      "inheritLocationSharing",
      "preferredRecoveryWorkspace",
      "planSignIn",
    ] as const) {
      expect(standard.has(capability)).toBe(true);
      expect(guest.has(capability)).toBe(false);
    }
    expect(standard.has("cftSwarmRequests")).toBe(true);
    expect(guest.has("cftSwarmRequests")).toBe(false);
    expect(getWorkspaceCapabilities({}).has("cftSwarmRequests")).toBe(false);
    expect(getWorkspaceCapabilities({}).has("localDrive")).toBe(true);
    expect(getWorkspaceCapabilities(undefined).size).toBe(0);
    expect(getWorkspaceCapabilities({ kind: "unknown" }).size).toBe(0);
  });
});
