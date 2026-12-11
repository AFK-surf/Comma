// Main's start makes proactivity after the session settles, by when the client core has usually named its workspace:
// that workspace (and its owner's automatic messages) must reach lanes F, T and R when they attach.
import { describe, expect, it } from "vitest";

import { ProactivityWorkspaceSync } from "../workspace-sync";

function sync() {
  let sessionId: string | undefined = "session-1";
  const watches: {
    workspaceId: string;
    onValue: (value: unknown) => void;
    stopped: boolean;
  }[] = [];
  const calls: string[] = [];
  const service = new ProactivityWorkspaceSync({
    sessionId: () => sessionId,
    watchAutomatic: (workspaceId, onValue) => {
      const watch = { workspaceId, onValue, stopped: false };
      watches.push(watch);
      return () => void (watch.stopped = true);
    },
  });
  const features: string[] = [];
  const lane = {
    setFeatureEnabled: (enabled: boolean) => void features.push(`lane ${enabled}`),
    setAuthorization: (identity: {
      sessionId: string | undefined;
      workspaceId: string | undefined;
    }) =>
      void calls.push(
        `lane ${identity.sessionId ?? "-"} ${identity.workspaceId ?? "-"}`
      ),
  };
  const proposals = {
    setFeatureEnabled: (enabled: boolean) => void features.push(`proposals ${enabled}`),
    setAuthorization: (identity: {
      sessionId: string | undefined;
      workspaceId: string | undefined;
    }) =>
      void calls.push(
        `proposals ${identity.sessionId ?? "-"} ${identity.workspaceId ?? "-"}`
      ),
    setEligibility: (next: {
      soleMemberPersonal: boolean;
      automaticMessages: boolean;
    }) =>
      void calls.push(`eligible ${next.soleMemberPersonal} ${next.automaticMessages}`),
  };
  return {
    service,
    lane,
    proposals,
    calls,
    features,
    watches,
    signOut: () => (sessionId = undefined),
  };
}

describe("ProactivityWorkspaceSync", () => {
  it("a workspace named before proactivity is made reaches it when it attaches, with the owner's switch", () => {
    const t = sync();
    // The core names the personal workspace while the session settles: nothing to tell yet.
    t.service.workspaceChanged({ id: "ws-1", kind: "standard" });
    expect(t.calls).toEqual([]);
    t.service.attach({ lane: t.lane, proposals: t.proposals });
    expect(t.calls).toEqual([
      "lane session-1 ws-1",
      "proposals session-1 ws-1",
      "eligible true false",
    ]);
    expect(t.watches.map((watch) => watch.workspaceId)).toEqual(["ws-1"]);
    t.watches[0]!.onValue({ kind: "ready", groupId: "g", enabled: true });
    expect(t.calls.at(-1)).toBe("eligible true true");
  });

  it("a team workspace is not eligible and its switch is not watched; another workspace stops the old watch", () => {
    const t = sync();
    t.service.attach({ lane: t.lane, proposals: t.proposals });
    t.service.workspaceChanged({ id: "ws-1", kind: "standard" });
    t.service.workspaceChanged({ id: "team-1", kind: "team" });
    expect(t.watches[0]!.stopped).toBe(true);
    expect(t.watches).toHaveLength(1);
    expect(t.calls.at(-1)).toBe("eligible false false");
    // An answer of the old workspace's watch changes nothing.
    t.watches[0]!.onValue({ kind: "ready", enabled: true });
    expect(t.calls.at(-1)).toBe("eligible false false");
  });

  it("signed out, the lanes have no workspace", () => {
    const t = sync();
    t.service.workspaceChanged({ id: "ws-1", kind: "standard" });
    t.service.attach({ lane: t.lane, proposals: t.proposals });
    t.signOut();
    t.service.sync();
    expect(t.calls.slice(-3)).toEqual([
      "lane - -",
      "proposals - -",
      "eligible true false",
    ]);
    expect(t.watches[0]!.stopped).toBe(true);
  });

  it("the server's flag reaches lanes F, T and R whenever it comes, before they exist too", () => {
    const t = sync();
    t.service.featureChanged(true);
    expect(t.features).toEqual([]);
    t.service.attach({ lane: t.lane, proposals: t.proposals });
    expect(t.features).toEqual(["lane true", "proposals true"]);
    t.service.featureChanged(false);
    expect(t.features.slice(-2)).toEqual(["lane false", "proposals false"]);
  });
});
