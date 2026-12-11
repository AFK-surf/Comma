import type { SessionProductLease } from "@comma/session-contract";
import { describe, expect, it } from "vitest";

import { createFileDecideClient, FILE_DECIDE_PATH } from "../file-decide-client";
import type { FileDecideRequest } from "../lane-f-engine";

const lease: SessionProductLease = {
  audience: "https://api.comma.test",
  authorityInstanceId: "authority-1",
  generation: 1,
  sessionId: "session-1",
};

const request: FileDecideRequest = {
  input_text: "send the budget file",
  app_category: "mail",
  local_date: "2026-05-15",
  candidates: [
    {
      id: "c0",
      name: "budget.xlsx",
      ext: "xlsx",
      age_sec: 12,
      modified_date: "2026-05-14",
      intent: "download",
      edge_match: false,
    },
    {
      id: "c1",
      name: "budget-2025.xlsx",
      ext: "xlsx",
      modified_date: "2025-11-02",
      intent: "saved",
      edge_match: false,
    },
  ],
  remaining_budget_ms: 0.4,
};

function client(answer: unknown, status = 200) {
  const sent: { path: string; body: unknown }[] = [];
  const decide = createFileDecideClient({
    lease: () => lease,
    workspaceId: () => "w1",
    send: async (outgoing, url) => {
      sent.push({ path: url.pathname, body: await outgoing.json() });
      return new Response(JSON.stringify(answer), { status });
    },
  });
  return { decide, sent };
}

describe("createFileDecideClient", () => {
  it("posts exactly the server's whitelisted fields, with the budget kept in 1..500", async () => {
    const { decide, sent } = client({
      ok: true,
      need_bp: 9_000,
      pick: "c0",
      top1_bp: 9_000,
      margin_bp: 4_000,
      none_bp: 100,
      model: "m",
      elapsed_ms: 40,
    });
    expect(await decide(request, new AbortController().signal)).toMatchObject({
      pick: "c0",
    });
    expect(sent).toEqual([
      {
        path: FILE_DECIDE_PATH,
        body: {
          workspace_id: "w1",
          input_text: "send the budget file",
          app_category: "mail",
          local_date: "2026-05-15",
          candidates: [
            {
              id: "c0",
              name: "budget.xlsx",
              ext: "xlsx",
              age_sec: 12,
              modified_date: "2026-05-14",
              intent: "download",
              edge_match: false,
            },
            // A file of unknown age carries no `age_sec`.
            {
              id: "c1",
              name: "budget-2025.xlsx",
              ext: "xlsx",
              modified_date: "2025-11-02",
              intent: "saved",
              edge_match: false,
            },
          ],
          remaining_budget_ms: 1,
        },
      },
    ]);
  });

  it("answers null for a skipped ranking or a refusal", async () => {
    const skipped = client({
      ok: false,
      skipped_reason: "budget_exhausted",
      elapsed_ms: 1,
    });
    expect(await skipped.decide(request, new AbortController().signal)).toBeNull();
    const refused = client({ error: "invalid" }, 400);
    expect(await refused.decide(request, new AbortController().signal)).toBeNull();
  });
});
