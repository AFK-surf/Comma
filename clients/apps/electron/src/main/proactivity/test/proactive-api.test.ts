import { isValidDemoHtml, proactiveDraftPreviewSchema } from "@comma/native-bridge";
import { describe, expect, it } from "vitest";

import { createProactiveApi, previewLeaseWireSchema } from "../proactive-api";

const LEASE = {
  authorityInstanceId: "auth-1",
  audience: "comma-api" as const,
  sessionId: "sess-1",
  generation: 1,
};

function apiFor(handler: (request: Request, url: URL) => Response) {
  return createProactiveApi({
    lease: () => LEASE,
    send: async (request, url) => handler(request, url),
  });
}

function makeDraftHandleWire(title: string) {
  return {
    draft_id: "draft-1",
    draft_rev: 1,
    root_key: "rk1:0123456789abcdef0123456789abcdef",
    mail_key: "mail-1",
    title,
    expires_at_ms: 2_000_000,
  };
}

function makeProposalWire(title: string) {
  return {
    key: "mail-1",
    lane: "R" as const,
    root_key: "rk1:0123456789abcdef0123456789abcdef",
    intent_epoch: "ie-1",
    draft_id: "draft-1",
    draft_rev: 1,
    title,
    expires_at_ms: 2_000_000,
  };
}

function makeDemoPreviewWire(overrides: Record<string, unknown> = {}) {
  return {
    draft_id: "draft-demo",
    draft_rev: 2,
    row_generation: 1,
    root_key: "rk1:0123456789abcdef0123456789abcdef",
    mail_key: "mail-demo",
    intent_epoch: "ie-demo",
    title: "Demo",
    body_markdown: "Caption",
    artifact_kind: "demo",
    artifact_mime: "text/html",
    demo_html: "<p>ok</p>",
    evidence_rev: "ev-1",
    valid_until_ms: 1_060_000,
    expires_at_ms: 4_600_000,
    snapshot_at_ms: 1_000_000,
    stale_unverified: false,
    discussion_updated: false,
    contributing_sources: [],
    ...overrides,
  };
}

function makeLeaseWire(overrides: Record<string, unknown> = {}) {
  return {
    lease_only: true,
    draft_id: "draft-demo",
    draft_rev: 2,
    row_generation: 1,
    valid_until_ms: 1_060_000,
    expires_at_ms: 4_600_000,
    stale_unverified: false,
    discussion_updated: false,
    ...overrides,
  };
}

describe("proactive-api wire validation (B1, S2, S3)", () => {
  it("B1: enforces UTF-16 code unit <= 160 title bound (80x 📊 pass, 81x 📊 reject) across proposal, list, and preview", async () => {
    const title80 = "📊".repeat(80);
    const title81 = "📊".repeat(81);
    expect(title80.length).toBe(160);
    expect(title81.length).toBe(162);

    let body: unknown;
    const api = apiFor(() => Response.json(body));
    const signal = new AbortController().signal;

    // proposal (claim)
    const claimReq = {
      workspace_id: "ws-1",
      anchor_type: "slack" as const,
      anchor_key: "rk1:0123456789abcdef0123456789abcdef",
      device_id: "dev-1",
      auth_epoch: 1,
      client_ts: 1_000_000,
    };
    body = { ok: true, proposal: makeProposalWire(title80) };
    const claimPass = await api.claim(claimReq, signal);
    expect(claimPass.ok).toBe(true);
    if (claimPass.ok) expect(claimPass.value.proposal?.title).toBe(title80);

    body = { ok: true, proposal: makeProposalWire(title81) };
    expect(await api.claim(claimReq, signal)).toMatchObject({
      ok: false,
      errorCode: "bad_answer",
    });

    // list (listActiveDrafts)
    body = { drafts: [makeDraftHandleWire(title80)] };
    const listPass = await api.listActiveDrafts("ws-1", signal);
    expect(listPass.ok).toBe(true);
    if (listPass.ok) expect(listPass.value[0]?.title).toBe(title80);

    body = { drafts: [makeDraftHandleWire(title81)] };
    expect(await api.listActiveDrafts("ws-1", signal)).toMatchObject({
      ok: false,
      errorCode: "bad_answer",
    });

    // preview
    body = makeDemoPreviewWire({ title: title80 });
    const previewPass = await api.preview("ws-1", "draft-demo", signal, 2);
    expect(previewPass.ok).toBe(true);
    if (previewPass.ok) {
      expect(previewPass.value.title).toBe(title80);
      expect(proactiveDraftPreviewSchema.safeParse(previewPass.value).success).toBe(
        true
      );
    }

    body = makeDemoPreviewWire({ title: title81 });
    expect(await api.preview("ws-1", "draft-demo", signal, 2)).toMatchObject({
      ok: false,
      errorCode: "bad_answer",
    });
  });

  it("S2: rejects lease_only=true payloads carrying body_markdown, image_base64, or demo_html", async () => {
    expect(previewLeaseWireSchema.safeParse(makeLeaseWire()).success).toBe(true);

    for (const forbidden of [
      { body_markdown: "secret body" },
      { body_markdown: "" },
      { image_base64: "iVBORw0KGgo=" },
      { demo_html: "<p>secret</p>" },
    ]) {
      const payload = makeLeaseWire(forbidden);
      expect(previewLeaseWireSchema.safeParse(payload).success).toBe(false);

      const api = apiFor(() => Response.json(payload));
      expect(
        await api.previewLease("ws-1", "draft-demo", 2, new AbortController().signal)
      ).toMatchObject({ ok: false, errorCode: "bad_answer" });
    }
  });

  it("S3: rejects JSON-escaped lone surrogates in demo_html and accepts supplementary-plane UTF-8", async () => {
    const signal = new AbortController().signal;

    for (const rawJson of [
      JSON.stringify(makeDemoPreviewWire({ demo_html: "__SURROGATE__" })).replace(
        "__SURROGATE__",
        "<p>\\uD800</p>"
      ),
      JSON.stringify(makeDemoPreviewWire({ demo_html: "__SURROGATE__" })).replace(
        "__SURROGATE__",
        "<p>\\uDC00</p>"
      ),
    ]) {
      const parsed = JSON.parse(rawJson) as { demo_html: string };
      expect(isValidDemoHtml(parsed.demo_html)).toBe(false);

      const api = apiFor(
        () =>
          new Response(rawJson, {
            status: 200,
            headers: { "content-type": "application/json" },
          })
      );
      expect(await api.preview("ws-1", "draft-demo", signal, 2)).toMatchObject({
        ok: false,
        errorCode: "bad_answer",
      });
    }

    const emojiHtml = "<p>📊</p>";
    expect(isValidDemoHtml(emojiHtml)).toBe(true);
    const api = apiFor(() =>
      Response.json(makeDemoPreviewWire({ demo_html: emojiHtml }))
    );
    const okRes = await api.preview("ws-1", "draft-demo", signal, 2);
    expect(okRes.ok).toBe(true);
    if (okRes.ok && okRes.value.artifactKind === "demo") {
      expect(okRes.value.demoHtml).toBe(emojiHtml);
      expect(proactiveDraftPreviewSchema.safeParse(okRes.value).success).toBe(true);
    }
  });

  it("rejects invalid UTF-8 byte 0xFF in HTTP response stream while accepting valid U+FFFD and 📊", async () => {
    const signal = new AbortController().signal;
    const rawBytes = Buffer.from(
      JSON.stringify(makeDemoPreviewWire({ demo_html: "<p>X</p>" })),
      "utf8"
    );
    const badBytes = Buffer.from(rawBytes);
    const xIdx = badBytes.indexOf("X");
    expect(xIdx).toBeGreaterThan(-1);
    badBytes[xIdx] = 0xff;

    const badApi = apiFor(
      () =>
        new Response(badBytes, {
          status: 200,
          headers: { "content-type": "application/json" },
        })
    );
    expect(await badApi.preview("ws-1", "draft-demo", signal, 2)).toMatchObject({
      ok: false,
      errorCode: "bad_answer",
    });

    const validHtml = "<p>\uFFFD📊</p>";
    const validBytes = Buffer.from(
      JSON.stringify(makeDemoPreviewWire({ demo_html: validHtml })),
      "utf8"
    );
    expect(validBytes.includes(Buffer.from([0xef, 0xbf, 0xbd]))).toBe(true);
    const validApi = apiFor(
      () =>
        new Response(validBytes, {
          status: 200,
          headers: { "content-type": "application/json" },
        })
    );
    const validRes = await validApi.preview("ws-1", "draft-demo", signal, 2);
    expect(validRes.ok).toBe(true);
    if (validRes.ok && validRes.value.artifactKind === "demo") {
      expect(validRes.value.demoHtml).toBe(validHtml);
    }
  });

  it("parses existingTask coordinates on 409 already_accepted and ignores incomplete or malformed payloads", async () => {
    const signal = new AbortController().signal;
    const input = {
      workspaceId: "ws-1",
      mailKey: "mail-1",
      lane: "R" as const,
      draftId: "draft-1",
      draftRev: 1,
      intentEpoch: "ie-1",
      target: { kind: "sandbox" as const },
    };

    const withCoords = apiFor(() =>
      Response.json(
        {
          error: "already_accepted",
          task_id: "task_01ABC",
          group_id: "grp-01:DEF",
          conversation_id: "conv.01_GHI",
        },
        { status: 409 }
      )
    );
    expect(await withCoords.applyTask(input, signal)).toEqual({
      ok: false,
      status: 409,
      errorCode: "already_accepted",
      retryable: false,
      noEffect: true,
      existingTask: {
        taskId: "task_01ABC",
        groupId: "grp-01:DEF",
        conversationId: "conv.01_GHI",
      },
    });

    for (const badBody of [
      { error: "already_accepted" },
      { error: "already_accepted", task_id: "t-1", conversation_id: "c-1" },
      {
        error: "already_accepted",
        task_id: "t-1",
        group_id: "",
        conversation_id: "c-1",
      },
      {
        error: "already_accepted",
        task_id: "t-1",
        group_id: "../escape",
        conversation_id: "c-1",
      },
      {
        error: "already_accepted",
        task_id: ".",
        group_id: "g-1",
        conversation_id: "c-1",
      },
      {
        error: "already_accepted",
        task_id: "t-1",
        group_id: "..",
        conversation_id: "c-1",
      },
      {
        error: "already_accepted",
        task_id: "t-1",
        group_id: "g-1",
        conversation_id: "c 1",
      },
      {
        error: "already_accepted",
        task_id: "t".repeat(257),
        group_id: "g-1",
        conversation_id: "c-1",
      },
    ]) {
      const api = apiFor(() => Response.json(badBody, { status: 409 }));
      const res = await api.applyTask(input, signal);
      expect(res).toEqual({
        ok: false,
        status: 409,
        errorCode: "already_accepted",
        retryable: false,
        noEffect: true,
      });
      if (!res.ok) expect(res.existingTask).toBeUndefined();
    }
  });

  it("anchorTrigger preserves lane and rootKey from async lane R response", async () => {
    const api = apiFor(() =>
      Response.json(
        {
          ok: true,
          skipped_reason: null,
          root_key: "rk1:0123456789abcdef0123456789abcdef",
          lane: "R",
          claimed: false,
          proposal: null,
        },
        { status: 200 }
      )
    );
    const res = await api.anchorTrigger(
      {
        workspace_id: "ws-1",
        anchor_type: "github",
        anchor_key: "github:acme/api#7",
        breakpoint_kind: "idle_pause",
        device_id: "dev-1",
        auth_epoch: 1,
        client_ts: 1_797_000_000_000,
      },
      new AbortController().signal
    );
    expect(res).toEqual({
      ok: true,
      value: {
        ok: true,
        skippedReason: null,
        lane: "R",
        rootKey: "rk1:0123456789abcdef0123456789abcdef",
        proposal: null,
      },
    });
  });
});
