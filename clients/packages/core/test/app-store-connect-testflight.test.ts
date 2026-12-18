import { describe, expect, it } from "vitest";
import { ascOptimistic } from "../src/app-store-connect.ts";
import type { AscTestflight } from "../src/contract.ts";

const read = (): AscTestflight => ({
  app_id: "app",
  builds: [
    {
      id: "b1",
      app_version: "1.0",
      build_number: "1",
      processing_state: "VALID",
      expired: false,
      expiration_date: null,
      expires_in_days: 80,
      uploaded_date: null,
      internal_build_state: "IN_BETA_TESTING",
      external_build_state: null,
      beta_review_state: null,
      beta_groups: [{ id: "internal", name: "Team", is_internal_group: true }],
      what_to_test: [],
    },
  ],
  beta_groups: [
    {
      id: "internal",
      name: "Team",
      is_internal_group: true,
      public_link_enabled: false,
      public_link: null,
      tester_count: 2,
    },
    {
      id: "public",
      name: "Public",
      is_internal_group: false,
      public_link_enabled: true,
      public_link: "https://testflight.apple.com/join/x",
      tester_count: 5,
    },
  ],
  beta_testers: [
    {
      id: "t1",
      email: "a@example.com",
      first_name: null,
      last_name: null,
      invite_type: "EMAIL",
      state: "INSTALLED",
      beta_group_ids: ["public"],
    },
  ],
});

const testflight = (op: string, body: Record<string, unknown>, data = read()) =>
  ascOptimistic("testflight", op, body, data) as AscTestflight;

describe("TestFlight changes shown before App Store Connect answers", () => {
  it("gives a build to its first external group, which then waits for Beta review", () => {
    const next = testflight("builds", {
      action: "add_to_groups",
      build_id: "b1",
      beta_group_ids: ["public"],
    });
    expect(next.builds[0]!.beta_groups.map((group) => group.id)).toEqual([
      "internal",
      "public",
    ]);
    expect(next.builds[0]!.external_build_state).toBe("READY_FOR_BETA_SUBMISSION");

    const back = testflight(
      "builds",
      { action: "remove_from_groups", build_id: "b1", beta_group_ids: ["public"] },
      next
    );
    expect(back.builds[0]!.beta_groups.map((group) => group.id)).toEqual(["internal"]);
  });

  it("expires a build", () => {
    const next = testflight("builds", { action: "expire", build_id: "b1" });
    expect(next.builds[0]).toMatchObject({
      expired: true,
      internal_build_state: "EXPIRED",
    });
  });

  it("takes a tester out of a group and counts one fewer", () => {
    const next = testflight("testers", {
      action: "remove",
      tester_id: "t1",
      beta_group_ids: ["public"],
    });
    expect(next.beta_testers[0]!.beta_group_ids).toEqual([]);
    expect(next.beta_groups[1]!.tester_count).toBe(4);
  });

  it("turns a group's public link off", () => {
    const next = testflight("groups", {
      action: "update",
      beta_group_id: "public",
      public_link_enabled: false,
    });
    expect(next.beta_groups[1]!.public_link_enabled).toBe(false);
  });
});
