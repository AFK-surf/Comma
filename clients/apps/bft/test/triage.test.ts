import { describe, expect, it } from "vitest";
import type { BftTriageKnowledge } from "../src/api";
import { knowledgeCounts } from "../src/triageModel";

describe("Knowledge counts", () => {
  it("counts a member once, with sourced subjects, decisions and retained context", () => {
    const knowledge = {
      status: "ok",
      assertions: [
        {
          id: "a1",
          kind: "decision",
          content: "Ship",
          observed_at: null,
          source: { type: "slack_receipt", ref: "s3://r" },
          subjects: [
            { kind: "person", id: "u1", name: "Maya" },
            { kind: "project", id: "p1", name: "Bridge" },
          ],
          uses: [],
        },
      ],
      members: [{ id: "u1", name: "Maya", role: "admin", source_ref: null }],
      retained: [
        {
          id: "r1",
          kind: "decision",
          name: "Owner",
          content: "Dana",
          confidence: null,
          source_count: 1,
          updated_at_ms: null,
        },
        {
          id: "r2",
          kind: "context",
          name: "Hours",
          content: "P1",
          confidence: null,
          source_count: 1,
          updated_at_ms: null,
        },
      ],
      usage: "available",
      usage_complete: true,
      retained_status: "available",
      incomplete: false,
      imported: { status: "off", grounding: false, items: [] },
    } satisfies BftTriageKnowledge;
    expect(knowledgeCounts(knowledge)).toEqual({
      person: 1,
      project: 1,
      decision: 2,
      context: 1,
    });
  });
});
