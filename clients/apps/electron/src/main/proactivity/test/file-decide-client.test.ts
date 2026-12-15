import type { SessionProductLease } from "@comma/session-contract";
import { describe, expect, it } from "vitest";

import { createFileDecideClient, FILE_DECIDE_PATH } from "../proactive-api";
import { T1_BUDGET_MS, type FileDecideRequest } from "../lane-f-engine";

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
  it("sends only the canonical type and key with an empty reply", async () => {
    const { decide, sent } = client(null);
    const anchor = {
      type: "github" as const,
      key: "github:acme/api/issues/7",
      url: "https://example.test/private",
    };
    await decide({ ...request, anchor, input_text: "" }, new AbortController().signal);
    expect(sent[0]!.body).toEqual({
      ...request,
      input_text: "",
      workspace_id: "w1",
      remaining_budget_ms: 1,
      anchor: { type: "github", key: anchor.key },
    });
  });

  it("posts exactly the server's whitelisted fields, with the budget kept in 1..2500", async () => {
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

    await decide(
      { ...request, remaining_budget_ms: T1_BUDGET_MS + 500 },
      new AbortController().signal
    );
    expect((sent[1]!.body as { remaining_budget_ms: number }).remaining_budget_ms).toBe(
      T1_BUDGET_MS
    );
  });

  it("keeps ranking independent from draft capabilities and cancels refusals", async () => {
    const aborted = new AbortController();
    let calls = 0;
    let canceled = false;
    let outgoing: Request | undefined;
    const decide = createFileDecideClient({
      lease: () => lease,
      workspaceId: () => "w1",
      send: async (message) => {
        calls++;
        outgoing = message;
        return new Response(
          new ReadableStream({
            cancel() {
              canceled = true;
            },
          }),
          { status: 403 }
        );
      },
    });
    aborted.abort();
    expect(await decide(request, aborted.signal)).toBeNull();
    expect(calls).toBe(0);
    expect(await decide(request, new AbortController().signal)).toBeNull();
    expect(canceled).toBe(true);
    expect(outgoing!.headers.has("x-comma-client-capabilities")).toBe(false);
  });

  it("preserves skipped_reason for a skipped ranking and answers null for a refusal", async () => {
    const skipped = client({
      ok: false,
      skipped_reason: "budget_exhausted",
      elapsed_ms: 1,
    });
    expect(await skipped.decide(request, new AbortController().signal)).toMatchObject({
      ok: false,
      skipped_reason: "budget_exhausted",
    });
    const refused = client({ error: "invalid" }, 400);
    expect(await refused.decide(request, new AbortController().signal)).toBeNull();
  });

  it("forwards optional candidate context when present", async () => {
    const { decide, sent } = client(null);
    const withCtx: FileDecideRequest = {
      ...request,
      candidates: [
        { ...request.candidates[0]!, context: "Terminal: ECONNREFUSED 5432" },
        request.candidates[1]!,
      ],
    };
    await decide(withCtx, new AbortController().signal);
    const body = sent[0]!.body as { candidates: Record<string, unknown>[] };
    expect(body.candidates[0]?.context).toBe("Terminal: ECONNREFUSED 5432");
    expect("context" in body.candidates[1]!).toBe(false);
  });
});
