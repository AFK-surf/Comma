import { isValidDemoHtml, proactiveDraftPreviewSchema } from "@comma/native-bridge";
import { describe, expect, it } from "vitest";

import {
  createProactiveApi,
  previewLeaseWireSchema,
  SseFrameParser,
} from "../proactive-api";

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
  it("B1: normalizes draft titles (<=2048B, no control chars, clips at 160 scalars / 640B) across proposal, list, and preview", async () => {
    const title80 = "📊".repeat(80);
    const title165 = "📊".repeat(165); // 165 scalars, 660B -> clipped to 160 scalars (640B)
    const titleCtrl = "Bad\u0007title";
    const titleTooBig = "a".repeat(2049);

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

    body = { ok: true, proposal: makeProposalWire(title165) };
    const claimClipped = await api.claim(claimReq, signal);
    expect(claimClipped.ok).toBe(true);
    if (claimClipped.ok) {
      expect([...claimClipped.value.proposal!.title]).toHaveLength(160);
      expect(Buffer.byteLength(claimClipped.value.proposal!.title, "utf8")).toBe(640);
    }

    body = { ok: true, proposal: makeProposalWire(titleCtrl) };
    expect(await api.claim(claimReq, signal)).toMatchObject({
      ok: false,
      errorCode: "bad_answer",
    });

    body = { ok: true, proposal: makeProposalWire(titleTooBig) };
    expect(await api.claim(claimReq, signal)).toMatchObject({
      ok: false,
      errorCode: "bad_answer",
    });

    // list (listActiveDrafts): invalid items are skipped rather than failing the whole list
    body = { drafts: [makeDraftHandleWire(title80), makeDraftHandleWire(titleCtrl)] };
    const listPass = await api.listActiveDrafts("ws-1", signal);
    expect(listPass.ok).toBe(true);
    if (listPass.ok) {
      expect(listPass.value).toHaveLength(1);
      expect(listPass.value[0]?.title).toBe(title80);
    }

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

    body = makeDemoPreviewWire({ title: titleCtrl });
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

  it("maps proposal artifact_kind for prd/image/demo, omits when null/absent, and rejects unknown values", async () => {
    const claimReq = {
      workspace_id: "ws-1",
      anchor_type: "slack" as const,
      anchor_key: "rk1:0123456789abcdef0123456789abcdef",
      device_id: "dev-1",
      auth_epoch: 1,
      client_ts: 1_000_000,
    };
    const signal = new AbortController().signal;

    for (const kind of ["prd", "image", "demo"] as const) {
      const api = apiFor(() =>
        Response.json({
          ok: true,
          proposal: { ...makeProposalWire("Draft"), artifact_kind: kind },
        })
      );
      const res = await api.claim(claimReq, signal);
      expect(res.ok).toBe(true);
      if (res.ok) expect(res.value.proposal?.artifactKind).toBe(kind);
    }

    for (const extra of [{}, { artifact_kind: null }]) {
      const api = apiFor(() =>
        Response.json({
          ok: true,
          proposal: { ...makeProposalWire("Draft"), ...extra },
        })
      );
      const res = await api.claim(claimReq, signal);
      expect(res.ok).toBe(true);
      if (res.ok) expect(res.value.proposal?.artifactKind).toBeUndefined();
    }

    const badApi = apiFor(() =>
      Response.json({
        ok: true,
        proposal: { ...makeProposalWire("Draft"), artifact_kind: "video" },
      })
    );
    expect(await badApi.claim(claimReq, signal)).toMatchObject({
      ok: false,
      errorCode: "bad_answer",
    });
  });

  it("SseFrameParser handles split lines, CRLF, keepalive comments, and multi-line data", () => {
    const parser = new SseFrameParser();
    expect(parser.feed(": keepalive\n\nevent: connec")).toEqual([]);
    expect(parser.feed('ted\r\ndata: {"ok":true}\r\n\r\nevent: draft_ready\n')).toEqual(
      [{ event: "connected", data: '{"ok":true}' }]
    );
    expect(parser.feed('data: {"a":1,\ndata: "b":2}\n\n')).toEqual([
      { event: "draft_ready", data: '{"a":1,\n"b":2}' },
    ]);
  });

  it("subscribeEvents, streamDraft, steerDraft (JSON & SSE), and muteScope wire contracts", async () => {
    const signal = new AbortController().signal;
    const prdPreview = {
      draft_id: "draft-1",
      draft_rev: 2,
      row_generation: 1,
      valid_until_ms: 2_000_000,
      expires_at_ms: 3_000_000,
      stale_unverified: false,
      discussion_updated: false,
      root_key: "notion:0123456789abcdef0123456789abcdef",
      mail_key: "mail-1",
      intent_epoch: "ie-1",
      title: "Comparison",
      body_markdown: "# Comparison\nOption A vs B",
      evidence_rev: "ev-1",
      snapshot_at_ms: 1_000_000,
      contributing_sources: [],
    };

    const seenRequests: Array<{ method: string; path: string; body?: unknown }> = [];
    const api = apiFor((request, url) => {
      seenRequests.push({
        method: request.method,
        path: `${url.pathname}${url.search}`,
      });
      if (url.pathname.endsWith("/events")) {
        const sse = `: keepalive\n\nevent: connected\ndata: {}\n\nevent: draft_ready\ndata: ${JSON.stringify(
          {
            workspace_id: "ws-1",
            root_key: "notion:0123456789abcdef0123456789abcdef",
            draft_id: "draft-1",
            draft_rev: 2,
            artifact_kind: "prd",
            title: "Comparison",
            expires_at_ms: 3_000_000,
          }
        )}\n\n`;
        return new Response(sse, {
          status: 200,
          headers: { "content-type": "text/event-stream" },
        });
      }
      if (url.pathname.endsWith("/stream")) {
        const sse =
          `event: chunk\ndata: {"delta":"# Comp"}\n\n` +
          `event: chunk\ndata: {"delta":"arison"}\n\n` +
          `event: done\ndata: ${JSON.stringify(prdPreview)}\n\n`;
        return new Response(sse, {
          status: 200,
          headers: { "content-type": "text/event-stream" },
        });
      }
      if (url.pathname.endsWith("/steer")) {
        const accept = request.headers.get("accept") ?? "";
        if (accept.includes("text/event-stream")) {
          const sse =
            `event: chunk\ndata: {"delta":"Shorter"}\n\n` +
            `event: done\ndata: ${JSON.stringify({ ...prdPreview, draft_rev: 3 })}\n\n`;
          return new Response(sse, {
            status: 200,
            headers: { "content-type": "text/event-stream" },
          });
        }
        return Response.json({ ...prdPreview, draft_rev: 3 });
      }
      if (url.pathname.endsWith("/scopes/mute")) {
        return Response.json({ ok: true });
      }
      return Response.json({ error: "not_found" }, { status: 404 });
    });

    let connected = 0;
    const ready: unknown[] = [];
    const sub = await api.subscribeEvents!(
      "ws-1",
      {
        onConnected: () => connected++,
        onDraftReady: (ev) => ready.push(ev),
      },
      signal
    );
    expect(sub).toEqual({ ok: true, value: null });
    expect(connected).toBe(1);
    expect(ready).toEqual([
      {
        workspaceId: "ws-1",
        rootKey: "notion:0123456789abcdef0123456789abcdef",
        draftId: "draft-1",
        draftRev: 2,
        artifactKind: "prd",
        title: "Comparison",
        expiresAtMs: 3_000_000,
      },
    ]);

    const chunks: string[] = [];
    const streamed = await api.streamDraft!(
      { workspaceId: "ws-1", draftId: "draft-1", expectedDraftRev: 2 },
      (d) => chunks.push(d),
      signal
    );
    expect(chunks).toEqual(["# Comp", "arison"]);
    expect(streamed.ok).toBe(true);
    if (streamed.ok) expect(streamed.value.draftRev).toBe(2);

    const steerChunks: string[] = [];
    const steeredSse = await api.steerDraft!(
      {
        workspaceId: "ws-1",
        draftId: "draft-1",
        draftRev: 2,
        instruction: "Make it shorter",
        stream: true,
      },
      (d) => steerChunks.push(d),
      signal
    );
    expect(steerChunks).toEqual(["Shorter"]);
    expect(steeredSse.ok).toBe(true);
    if (steeredSse.ok) expect(steeredSse.value.draftRev).toBe(3);

    const steeredJson = await api.steerDraft!(
      {
        workspaceId: "ws-1",
        draftId: "draft-1",
        draftRev: 2,
        instruction: "Make it shorter",
      },
      undefined,
      signal
    );
    expect(steeredJson.ok).toBe(true);

    const muted = await api.muteScope!(
      {
        workspaceId: "ws-1",
        scopeKey: "notion:0123456789abcdef0123456789abcdef",
        mode: "brief_only",
        label: "Q3 Spec",
      },
      signal
    );
    expect(muted).toEqual({ ok: true, value: null });
    expect(seenRequests.map((r) => `${r.method} ${r.path}`)).toEqual([
      "GET /v1/comma/proactive/events?workspace_id=ws-1",
      "GET /v1/comma/proactive/drafts/draft-1/stream?workspace_id=ws-1&expected_draft_rev=2",
      "POST /v1/comma/proactive/drafts/draft-1/steer",
      "POST /v1/comma/proactive/drafts/draft-1/steer",
      "POST /v1/comma/proactive/scopes/mute",
    ]);
  });

  it("normalizes draft_rev: 0 to null, enforces 64KiB non-done SSE frame cap, and propagates event: error", async () => {
    const signal = new AbortController().signal;

    // 1. draft_rev: 0 parses to null and never sends expected_draft_rev=0
    const seenUrls: string[] = [];
    const api = apiFor((_req, url) => {
      seenUrls.push(url.toString());
      if (url.pathname.endsWith("/claim")) {
        return Response.json({
          ok: true,
          proposal: {
            ...makeProposalWire("On-demand comparison"),
            draft_rev: 0,
            intent_only: true,
            deliverable_format: "comparison",
            site_host: "acme.feishu.cn",
          },
        });
      }
      if (url.pathname.endsWith("/stream")) {
        const sse = `event: error\ndata: ${JSON.stringify({
          error_code: "draft_rev_changed",
          retryable: false,
        })}\n\n`;
        return new Response(sse, {
          status: 200,
          headers: { "content-type": "text/event-stream" },
        });
      }
      return Response.json({ ok: true });
    });

    const claimed = await api.claim(
      {
        workspace_id: "ws-1",
        anchor_type: "desktop_note",
        anchor_key: "desktop_note:0123456789abcdef0123456789abcdef",
        device_id: "dev-1",
        auth_epoch: 1,
        client_ts: 1_000_000,
      },
      signal
    );
    expect(claimed.ok).toBe(true);
    if (claimed.ok) {
      expect(claimed.value.proposal?.draftRev).toBeNull();
      expect(claimed.value.proposal?.intentOnly).toBe(true);
      expect(claimed.value.proposal?.deliverableFormat).toBe("comparison");
      expect(claimed.value.proposal?.siteHost).toBe("acme.feishu.cn");
    }

    const streamedErr = await api.streamDraft!(
      { workspaceId: "ws-1", draftId: "draft-1", expectedDraftRev: 0 },
      () => undefined,
      signal
    );
    expect(seenUrls[1]).not.toContain("expected_draft_rev");
    expect(streamedErr).toMatchObject({
      ok: false,
      errorCode: "draft_rev_changed",
      retryable: false,
    });

    // 2. SseFrameParser rejects non-done frames > 64 KiB while allowing done frames up to 3.2 MiB
    const parser = new SseFrameParser();
    const bigNonDone = `event: delta\ndata: ${"x".repeat(70_000)}\n\n`;
    expect(() => parser.feed(bigNonDone)).toThrow("sse frame too large");
    const doneParser = new SseFrameParser();
    const bigDone = `event: done\ndata: ${"y".repeat(70_000)}\n\n`;
    const frames = doneParser.feed(bigDone);
    expect(frames).toHaveLength(1);
    expect(frames[0]?.event).toBe("done");
    expect(frames[0]?.data.length).toBe(70_000);
  });

  it("P1-4/P2-1: enforces exact 64KiB non-done streaming cap with reader.cancel()+bad_answer and stops immediately on done without EOF", async () => {
    // 1. Exact 64 KiB non-done frame passes; 64 KiB + 1 byte chunked/multiline throws immediately
    const exactParser = new SseFrameParser();
    const exactFrames = exactParser.feed(
      `event: chunk\ndata: ${"a".repeat(65_536)}\n\n`
    );
    expect(exactFrames).toHaveLength(1);
    expect(exactFrames[0]?.data.length).toBe(65_536);

    const overChunked = new SseFrameParser();
    overChunked.feed("event: chunk\n");
    overChunked.feed(`data: ${"a".repeat(40_000)}`);
    expect(() => overChunked.feed("a".repeat(25_537))).toThrow("sse frame too large");

    const overMultiLine = new SseFrameParser();
    overMultiLine.feed(`event: chunk\ndata: ${"b".repeat(65_530)}\n`);
    expect(() => overMultiLine.feed(`data: ${"b".repeat(6)}\n`)).toThrow(
      "sse frame too large"
    );

    // 2. Streaming >64KiB non-done frame cancels reader and returns bad_answer (retryable: false)
    let overCanceled = false;
    const encoder = new TextEncoder();
    const overStream = new ReadableStream<Uint8Array>({
      start(controller) {
        controller.enqueue(encoder.encode("event: chunk\n"));
        controller.enqueue(encoder.encode(`data: ${"x".repeat(40_000)}`));
        controller.enqueue(encoder.encode(`${"x".repeat(30_000)}\n\n`));
      },
      cancel() {
        overCanceled = true;
      },
    });
    const apiOver = createProactiveApi({
      lease: () => LEASE,
      send: async () =>
        new Response(overStream, {
          status: 200,
          headers: { "content-type": "text/event-stream" },
        }),
    });
    const overRes = await apiOver.streamDraft!(
      { workspaceId: "ws-1", draftId: "draft-1" },
      () => undefined,
      new AbortController().signal
    );
    expect(overCanceled).toBe(true);
    expect(overRes).toMatchObject({
      ok: false,
      errorCode: "bad_answer",
      retryable: false,
    });

    // 3. Receiving `done` frame without EOF returns immediately and cancels reader
    let doneCanceled = false;
    const donePayload = {
      draft_id: "draft-1",
      draft_rev: 1,
      row_generation: 1,
      root_key: "rk1:0123456789abcdef0123456789abcdef",
      mail_key: "mail-1",
      intent_epoch: "ie-1",
      title: "Draft title",
      artifact_kind: "prd",
      body_markdown: "# Ready\n",
      evidence_rev: "ev-1",
      valid_until_ms: 2_000_000,
      expires_at_ms: 3_000_000,
      snapshot_at_ms: 1_000_000,
      stale_unverified: false,
      discussion_updated: false,
      contributing_sources: [],
    };
    const noEofStream = new ReadableStream<Uint8Array>({
      start(controller) {
        controller.enqueue(
          encoder.encode(`event: done\ndata: ${JSON.stringify(donePayload)}\n\n`)
        );
        // Intentionally never call controller.close()!
      },
      cancel() {
        doneCanceled = true;
      },
    });
    const apiDone = createProactiveApi({
      lease: () => LEASE,
      send: async () =>
        new Response(noEofStream, {
          status: 200,
          headers: { "content-type": "text/event-stream" },
        }),
    });
    const doneRes = await apiDone.streamDraft!(
      { workspaceId: "ws-1", draftId: "draft-1" },
      () => undefined,
      new AbortController().signal
    );
    expect(doneRes.ok).toBe(true);
    expect(doneCanceled).toBe(true);
  });
});
