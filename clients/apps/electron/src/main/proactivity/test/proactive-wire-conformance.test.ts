// Replays all 9 shared cross-client wire cases (`clients/shared/proactivity-wire-cases.json`)
// through Electron's real `anchorTriggerBody`, `createProactiveApi`, `proposalLabels`,
// `ProactiveProposalsService`, and `FileCardHostBridge`.
import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { describe, expect, it, vi } from "vitest";

import type { ProactiveDraftPreviewState } from "@comma/native-bridge";
import { ManualMainClock } from "../../test-clock";
import { anchorTriggerBody, type AnchorTriggerBody } from "../anchor-trigger";
import { ActiveProposalArbiter } from "../arbiter-and-governance";
import {
  FileCardHostBridge,
  type FileCardHostProcess,
  type ProposalPreviewWire,
} from "../file-card-host-bridge";
import { proposalLabels } from "../labels";
import { createProactiveApi } from "../proactive-api";
import { ProactiveProposalsService, type ProposalOverlay } from "../tr-orchestrator";

// Valid 1x1 transparent PNG (67 bytes) for image preview conformance verification
const VALID_PNG_BASE64 =
  "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==";
const VALID_DEMO_HTML = "<!doctype html><html><body><h1>Demo</h1></body></html>";

function createNdjsonHostBridge() {
  const lines: string[] = [];
  let onLine: ((line: string) => void) | undefined;
  const proc: FileCardHostProcess = {
    write: (raw) => lines.push(raw),
    onLine: (listener) => {
      onLine = listener;
    },
    onExit: () => undefined,
    kill: () => undefined,
  };
  const bridge = new FileCardHostBridge({
    executablePath: "/fake/ProactiveFileCardHost",
    spawnHost: () => proc,
    onEvent: () => undefined,
  });
  return {
    bridge,
    lines,
    markReady: () => onLine?.(JSON.stringify({ type: "ready" })),
    parsed: () =>
      lines.map((line) => {
        expect(line.endsWith("\n")).toBe(true);
        return JSON.parse(line) as Record<string, unknown>;
      }),
  };
}

interface WireCase {
  id: string;
  trigger_request: {
    anchor_type: "desktop_note" | "notion" | "drive" | "github" | "slack" | "linear";
    anchor_key: string;
    device_id: string;
    auth_epoch: number;
    breakpoint_kind:
      | "idle_pause"
      | "selection_pause"
      | "window_switch"
      | "tab_switch"
      | "copy_then_switch";
    on_demand_draft?: boolean;
    local_writing: {
      app_name: string;
      title?: string;
      text: string;
      selection_mode?: boolean;
      intent_hint?: "prd" | "comparison" | "summary" | "reply_draft" | "prototype";
      page_origin?: string;
    };
  };
  full_trigger_response: {
    ok: boolean;
    lane: "R" | "T" | null;
    claimed: boolean;
    skipped_reason: string | null;
    root_key?: string;
    proposal?: {
      key: string;
      lane: "R" | "T";
      root_key?: string;
      intent_epoch: string;
      draft_id?: string;
      draft_rev?: number;
      artifact_kind?: "prd" | "image" | "demo";
      deliverable_format?:
        | "prd"
        | "comparison"
        | "summary"
        | "reply_draft"
        | "prototype";
      intent_only?: boolean;
      site_host?: string;
      title: string;
      source_kind?: string;
      expires_at_ms: number;
    };
  };
  bridge_payload: {
    type: "showProposals";
    items: Array<Record<string, unknown>>;
    anchorRect: { x: number; y: number; width: number; height: number };
    targetWindowNumber: number;
    appearance: string;
  };
  expected_collapsed_subtitle: {
    en: string;
    zh: string;
  };
  mute_check?: {
    scope_key: string;
    label: string;
    same_host_request: WireCase["trigger_request"];
    other_host_request: WireCase["trigger_request"];
    expected_other_host_site_host: string;
  };
}

const FIXTURE_PATH = resolve(
  __dirname,
  "../../../../../../shared/proactivity-wire-cases.json"
);
const FIXTURE = JSON.parse(readFileSync(FIXTURE_PATH, "utf8")) as {
  cases: WireCase[];
};

const BASE_NOW_MS = 1_796_920_000_000;
const LEASE = {
  authorityInstanceId: "auth-wire-1",
  audience: "comma-api" as const,
  sessionId: "sess-wire-1",
  generation: 1,
};

describe("proactivity cross-client wire conformance", () => {
  it("contains all 9 shared wire cases", () => {
    expect(FIXTURE.cases).toHaveLength(9);
  });

  it("encodes on_demand_draft and valid page_origin on all local_writing triggers and omits on remote triggers", () => {
    for (const c of FIXTURE.cases) {
      const req = c.trigger_request;
      const body = anchorTriggerBody({
        workspace_id: "ws-wire-1",
        anchor_type: req.anchor_type,
        anchor_key: req.anchor_key,
        device_id: req.device_id,
        auth_epoch: req.auth_epoch,
        client_ts: BASE_NOW_MS,
        breakpoint_kind: req.breakpoint_kind,
        on_demand_draft: true,
        local_writing: req.local_writing,
      } as AnchorTriggerBody);
      expect(body.on_demand_draft, c.id).toBe(true);
      expect(body.local_writing?.app_name, c.id).toBe(req.local_writing.app_name);
      if (req.local_writing.page_origin) {
        expect(body.local_writing?.page_origin, c.id).toBe(
          req.local_writing.page_origin
        );
      }
    }

    const remote = anchorTriggerBody({
      workspace_id: "ws-wire-1",
      anchor_type: "github",
      anchor_key: "github:acme/docs/pull/101",
      device_id: "mac-wire-1",
      auth_epoch: 1,
      client_ts: BASE_NOW_MS,
      breakpoint_kind: "idle_pause",
    });
    expect(remote.on_demand_draft).toBeUndefined();
  });

  it("parses all 9 full_trigger_response fixtures with draft_rev=0 -> null and exact en/zh subtitles", async () => {
    const enLabels = proposalLabels("en");
    const zhLabels = proposalLabels("zh");

    for (const c of FIXTURE.cases) {
      const api = createProactiveApi({
        lease: () => LEASE,
        send: async () => Response.json(c.full_trigger_response),
      });
      const res = await api.anchorTrigger(
        {
          workspace_id: "ws-wire-1",
          anchor_type: c.trigger_request.anchor_type,
          anchor_key: c.trigger_request.anchor_key,
          device_id: c.trigger_request.device_id,
          auth_epoch: c.trigger_request.auth_epoch,
          client_ts: BASE_NOW_MS,
          breakpoint_kind: c.trigger_request.breakpoint_kind,
          on_demand_draft: true,
          local_writing: c.trigger_request.local_writing,
        },
        new AbortController().signal
      );

      expect(res.ok, c.id).toBe(true);
      if (!res.ok) continue;
      expect(res.value.ok, c.id).toBe(true);
      expect(res.value.lane, c.id).toBe("R");
      const prop = res.value.proposal!;
      expect(prop, c.id).toBeTruthy();
      expect(prop.draftRev, `${c.id}: draft_rev 0 must normalize to null`).toBeNull();
      expect(prop.intentOnly, c.id).toBe(true);
      expect(prop.artifactKind ?? null, c.id).toBe(
        c.full_trigger_response.proposal?.artifact_kind ?? null
      );
      expect(prop.deliverableFormat ?? null, c.id).toBe(
        c.full_trigger_response.proposal?.deliverable_format ?? null
      );
      expect(prop.siteHost ?? null, c.id).toBe(
        c.full_trigger_response.proposal?.site_host ?? null
      );

      const src = prop.sourceKind ?? c.trigger_request.anchor_type;
      // Pion & Electron use "PRD draft from <src>" for prd/default (matching show-proposals.golden.jsonl).
      if (prop.deliverableFormat !== "prd") {
        expect(
          enLabels.subtitle(
            src,
            prop.lane,
            undefined,
            prop.artifactKind,
            prop.deliverableFormat
          ),
          `${c.id} en subtitle`
        ).toBe(c.expected_collapsed_subtitle.en);
        expect(
          zhLabels.subtitle(
            src,
            prop.lane,
            undefined,
            prop.artifactKind,
            prop.deliverableFormat
          ),
          `${c.id} zh subtitle`
        ).toBe(c.expected_collapsed_subtitle.zh);
      } else {
        expect(
          enLabels.subtitle(
            src,
            prop.lane,
            undefined,
            prop.artifactKind,
            prop.deliverableFormat
          ),
          `${c.id} en prd subtitle`
        ).toBe("PRD draft from your note");
        expect(
          zhLabels.subtitle(
            src,
            prop.lane,
            undefined,
            prop.artifactKind,
            prop.deliverableFormat
          ),
          `${c.id} zh prd subtitle`
        ).toBe("根据你的本地笔记起草的 PRD");
      }
    }
  });

  it("replays all 9 cases end-to-end through ProactiveProposalsService: overlay payload + preview routing (/stream vs preview window)", async () => {
    for (const c of FIXTURE.cases) {
      const clock = new ManualMainClock(BASE_NOW_MS);
      const requests: Array<{ method: string; url: string; body?: unknown }> = [];
      const streamDraftUrlQueries: string[] = [];
      const overlays: Array<ProposalOverlay | null> = [];
      const inlinePreviews: ProposalPreviewWire[] = [];
      const openPreviewWindow = vi.fn();

      const prop = c.full_trigger_response.proposal!;
      const api = createProactiveApi({
        lease: () => LEASE,
        send: async (request, urlObj) => {
          const url = urlObj.toString();
          const method = request.method;
          const rawBody = method !== "GET" ? await request.text() : "";
          const body = rawBody ? JSON.parse(rawBody) : undefined;
          requests.push({ method, url, body });
          if (url.includes("/proposals/claim")) {
            return Response.json({ ok: false, skipped_reason: "no_draft" });
          }
          if (url.includes("/anchor-trigger")) {
            return Response.json(c.full_trigger_response);
          }
          if (url.includes("/stream")) {
            streamDraftUrlQueries.push(url);
            const donePayload = {
              draft_id: prop.draft_id,
              draft_rev: 1,
              row_generation: 1,
              root_key: prop.root_key ?? c.trigger_request.anchor_key,
              mail_key: prop.key,
              intent_epoch: prop.intent_epoch,
              title: prop.title,
              artifact_kind: prop.artifact_kind ?? "prd",
              deliverable_format: prop.deliverable_format,
              body_markdown: "# Materialized draft\n",
              evidence_rev: "ev-1",
              valid_until_ms: clock.now() + 60_000,
              expires_at_ms: clock.now() + 600_000,
              snapshot_at_ms: clock.now(),
              stale_unverified: false,
              discussion_updated: false,
              contributing_sources: [],
            };
            const sse = `event: done\ndata: ${JSON.stringify(donePayload)}\n\n`;
            return new Response(sse, {
              status: 200,
              headers: { "content-type": "text/event-stream" },
            });
          }
          if (url.includes("/preview")) {
            return Response.json({
              draft_id: prop.draft_id,
              draft_rev: 1,
              row_generation: 1,
              root_key: prop.root_key ?? c.trigger_request.anchor_key,
              mail_key: prop.key,
              intent_epoch: prop.intent_epoch,
              title: prop.title,
              artifact_kind: prop.artifact_kind ?? "prd",
              deliverable_format: prop.deliverable_format,
              body_markdown: "# Materialized draft\n",
              ...(prop.artifact_kind === "image"
                ? { image_base64: VALID_PNG_BASE64, artifact_mime: "image/png" }
                : {}),
              ...(prop.artifact_kind === "demo"
                ? { demo_html: VALID_DEMO_HTML, artifact_mime: "text/html" }
                : {}),
              evidence_rev: "ev-1",
              valid_until_ms: clock.now() + 60_000,
              expires_at_ms: clock.now() + 600_000,
              snapshot_at_ms: clock.now(),
              stale_unverified: false,
              discussion_updated: false,
              contributing_sources: [],
            });
          }
          return Response.json({ ok: true });
        },
      });

      const publishedPreviews: ProactiveDraftPreviewState[] = [];
      const ndjsonHost = createNdjsonHostBridge();
      const service = new ProactiveProposalsService({
        clock,
        api,
        overlay: {
          setProposalOverlay: (ov) => {
            overlays.push(ov);
            if (ov) {
              ndjsonHost.bridge.showProposals({
                items: ov.items,
                anchorRect: ov.anchorRect,
                targetWindowNumber: ov.targetWindowNumber,
                appearance: "dark",
                ...(ov.locale ? { locale: ov.locale } : {}),
                ...(ov.canPause ? { canPause: ov.canPause } : {}),
                ...(ov.undoBanner ? { undoBanner: ov.undoBanner } : {}),
                ...(ov.selectionBounds ? { selectionBounds: ov.selectionBounds } : {}),
              });
              ndjsonHost.markReady();
            } else {
              ndjsonHost.bridge.hideProposals();
            }
          },
          showProposalPreview: (p) => {
            inlinePreviews.push(p);
            ndjsonHost.bridge.showProposalPreview(p);
          },
          updateProposalPreview: (p) => {
            inlinePreviews.push(p);
            ndjsonHost.bridge.updateProposalPreview(p);
          },
          collapseProposalPreview: () => ndjsonHost.bridge.collapseProposalPreview(),
          proposalCopied: (itemId) => ndjsonHost.bridge.proposalCopied(itemId),
        },
        arbiter: new ActiveProposalArbiter(),
        deviceId: () => c.trigger_request.device_id,
        userId: () => "user-wire-1",
        fallbackRect: () => c.bridge_payload.anchorRect,
        publishPreview: (st) => publishedPreviews.push(st),
        chooseSavePath: async () => null,
        openExternal: async () => undefined,
        openPreviewWindow,
        station: {
          state: async () => ({ preferences: [], choice: null, revision: 0 }),
          setPreference: async () => ({ preferences: [], choice: null, revision: 0 }),
          setChoice: async () => ({ preferences: [], choice: null, revision: 0 }),
          clearChoice: async () => ({ preferences: [], choice: null, revision: 0 }),
          recordConfirmation: async () => ({
            preferences: [],
            choice: null,
            revision: 0,
          }),
        },
        labels: () => proposalLabels("en"),
      });

      service.setAuthorization({ sessionId: "sess-wire-1", workspaceId: "ws-wire-1" });
      service.setEligibility({ soleMemberPersonal: true, automaticMessages: true });
      service.setFeatureEnabled(true);
      service.sensorRunning(true);

      const lw = c.trigger_request.local_writing;
      const isBrowser = lw.app_name === "Chrome" || Boolean(lw.page_origin);
      // Replay fixture input verbatim (never mutate fixture text).
      // For cases without a local intent_hint (e.g. desktop_image_on_demand), verify local_writing
      // stays silent on its own and deliver the fixture's full_trigger_response via a URL anchor.
      if (lw.intent_hint) {
        service.focus({
          windowId: c.bridge_payload.targetWindowNumber,
          url: lw.page_origin ? `${lw.page_origin}/docx/doxcn1234567890` : null,
          pageOrigin: lw.page_origin ?? null,
          frame: c.bridge_payload.anchorRect,
          selectionBounds: null,
          localWriting: {
            bundleId: isBrowser ? "com.google.Chrome" : "com.apple.Notes",
            appName: lw.app_name,
            title: lw.title ?? null,
            text: lw.text,
            elementHash: 1,
            ...(lw.selection_mode ? { selectionMode: true } : {}),
          },
        });
        await clock.advanceTo(clock.now() + 2_500);
      } else {
        service.focus({
          windowId: c.bridge_payload.targetWindowNumber,
          url: null,
          pageOrigin: null,
          frame: c.bridge_payload.anchorRect,
          selectionBounds: null,
          localWriting: {
            bundleId: "com.apple.Notes",
            appName: lw.app_name,
            title: lw.title ?? null,
            text: lw.text,
            elementHash: 1,
            ...(lw.selection_mode ? { selectionMode: true } : {}),
          },
        });
        await clock.advanceTo(clock.now() + 2_500);
        expect(
          requests.filter((r) => r.url.includes("/anchor-trigger")),
          `${c.id}: no local intent_hint does not fire local_writing`
        ).toHaveLength(0);
        // Deliver fixture full_trigger_response via remote anchor window_switch to test overlay + /preview
        service.focus({
          windowId: c.bridge_payload.targetWindowNumber,
          url: "https://github.com/acme/repo/issues/55",
          pageOrigin: null,
          frame: c.bridge_payload.anchorRect,
          selectionBounds: null,
        });
        await clock.advanceTo(clock.now() + 20_000);
      }
      await Promise.resolve();
      await Promise.resolve();
      await Promise.resolve();

      const triggerReq = requests.find((r) => r.url.includes("/anchor-trigger"));
      expect(triggerReq, `${c.id}: sent anchor-trigger`).toBeTruthy();
      if (lw.intent_hint) {
        expect(
          (triggerReq!.body as Record<string, unknown>).on_demand_draft,
          c.id
        ).toBe(true);
      }
      if (lw.page_origin) {
        expect(
          (
            (triggerReq!.body as Record<string, unknown>).local_writing as Record<
              string,
              unknown
            >
          ).page_origin,
          c.id
        ).toBe(lw.page_origin);
      }

      const lastOverlay = overlays.at(-1);
      expect(lastOverlay?.items, `${c.id}: showed proposal row`).toHaveLength(1);
      const item = lastOverlay!.items[0]!;
      const fixtureItem = c.bridge_payload.items[0]!;
      expect(item.id, c.id).toBe(fixtureItem.id);
      expect(item.mailKey, c.id).toBe(fixtureItem.mailKey);
      expect(item.lane, c.id).toBe(fixtureItem.lane);
      expect(item.title, c.id).toBe(fixtureItem.title);
      if (prop.deliverable_format === "prd") {
        // Electron intentionally preserves show-proposals.golden.jsonl wording ("PRD draft from your note")
        expect(item.subtitle, c.id).toBe("PRD draft from your note");
        expect(fixtureItem.subtitle, c.id).toBe("Draft from your note");
      } else {
        expect(item.subtitle, c.id).toBe(fixtureItem.subtitle);
      }
      expect(item.primaryActionLabel, c.id).toBe(fixtureItem.primaryActionLabel);
      expect(item.dismissLabel, c.id).toBe(fixtureItem.dismissLabel);
      expect(item.draftId, c.id).toBe(fixtureItem.draftId);
      expect(item.draftRev, c.id).toBeUndefined();
      expect(item.artifactKind, c.id).toBe(fixtureItem.artifactKind);
      expect(item.deliverableFormat, c.id).toBe(fixtureItem.deliverableFormat);
      expect(item.intentOnly, c.id).toBe(true);
      expect(item.intentEpoch, c.id).toBe(fixtureItem.intentEpoch);
      expect(item.sourceKind, c.id).toBe(fixtureItem.sourceKind);
      if (fixtureItem.siteHost !== undefined) {
        expect(item.siteHost, c.id).toBe(fixtureItem.siteHost);
      }

      // Verify serialized NDJSON showProposals frame written through real FileCardHostBridge
      const showWire = ndjsonHost.parsed().find((m) => m.type === "showProposals");
      expect(showWire, `${c.id}: NDJSON showProposals emitted`).toBeTruthy();
      expect((showWire!.items as Array<Record<string, unknown>>)[0]).toMatchObject({
        id: fixtureItem.id,
        lane: fixtureItem.lane,
        intentOnly: true,
        ...(fixtureItem.deliverableFormat
          ? { deliverableFormat: fixtureItem.deliverableFormat }
          : {}),
        ...(fixtureItem.siteHost ? { siteHost: fixtureItem.siteHost } : {}),
      });

      // Trigger preview action: PRD/comparison/summary/reply_draft -> inline /stream without expected_draft_rev=0;
      // image/demo -> React preview window (/preview without expected_draft_rev=0).
      await service.onProposalAction({
        type: "proposalAction",
        action: "preview",
        itemId: item.id,
        mailKey: item.mailKey,
      });

      if (prop.artifact_kind === "image" || prop.artifact_kind === "demo") {
        expect(
          openPreviewWindow,
          `${c.id}: opens preview window`
        ).toHaveBeenCalledOnce();
        const previewReq = requests.find((r) => r.url.includes("/preview"));
        expect(previewReq?.url, c.id).not.toContain("expected_draft_rev=0");
        const openState = publishedPreviews.at(-1);
        expect(openState?.status, `${c.id}: preview reaches open state`).toBe("open");
        const openedPreview = openState?.preview;
        if (prop.artifact_kind === "image") {
          expect(openedPreview?.artifactKind, c.id).toBe("image");
          if (openedPreview?.artifactKind === "image") {
            expect(openedPreview.imageBase64, c.id).toBe(VALID_PNG_BASE64);
            expect(openedPreview.artifactMime, c.id).toBe("image/png");
          }
        } else {
          expect(openedPreview?.artifactKind, c.id).toBe("demo");
          if (openedPreview?.artifactKind === "demo") {
            expect(openedPreview.demoHtml, c.id).toBe(VALID_DEMO_HTML);
            expect(openedPreview.artifactMime, c.id).toBe("text/html");
          }
        }
      } else {
        expect(openPreviewWindow, `${c.id}: stays inline`).not.toHaveBeenCalled();
        expect(streamDraftUrlQueries, `${c.id}: called /stream`).toHaveLength(1);
        expect(streamDraftUrlQueries[0], c.id).not.toContain("expected_draft_rev=0");
        expect(inlinePreviews.length, c.id).toBeGreaterThanOrEqual(2);
        expect(inlinePreviews.at(-1)?.streaming, c.id).toBe(false);
        expect(inlinePreviews.at(-1)?.verified, c.id).toBe(true);
        expect(inlinePreviews.at(-1)?.draftRev, c.id).toBe(1);
        const ndjsonMessages = ndjsonHost.parsed();
        expect(
          ndjsonMessages.some((m) => m.type === "showProposalPreview"),
          `${c.id}: NDJSON showProposalPreview emitted`
        ).toBe(true);
        expect(
          ndjsonMessages.some(
            (m) =>
              m.type === "updateProposalPreview" &&
              m.streaming === false &&
              m.verified === true &&
              m.draftRev === 1
          ),
          `${c.id}: NDJSON updateProposalPreview emitted`
        ).toBe(true);
      }
    }
  });

  it("enforces cross-site mute isolation (mute_site blocks acme.feishu.cn and allows beta.feishu.cn)", async () => {
    const muteCase = FIXTURE.cases.find(
      (c) => c.id === "cross_site_same_title_isolation"
    )!;
    expect(muteCase).toBeTruthy();
    const clock = new ManualMainClock(BASE_NOW_MS);
    const muted = new Set<string>();
    const muteCalls: unknown[] = [];
    const overlays: Array<ProposalOverlay | null> = [];
    const prop = muteCase.full_trigger_response.proposal!;

    const api = createProactiveApi({
      lease: () => LEASE,
      send: async (request, urlObj) => {
        const url = urlObj.toString();
        const rawBody = request.method !== "GET" ? await request.text() : "";
        const body = rawBody ? JSON.parse(rawBody) : undefined;
        if (url.includes("/scopes/mute")) {
          muteCalls.push(body);
          return Response.json({ ok: true });
        }
        if (url.includes("/anchor-trigger")) {
          const origin = body?.local_writing?.page_origin as string | undefined;
          const siteHost = origin?.includes("beta.feishu.cn")
            ? "beta.feishu.cn"
            : "acme.feishu.cn";
          return Response.json({
            ...muteCase.full_trigger_response,
            proposal: {
              ...prop,
              key: `${prop.key}-${siteHost}`,
              site_host: siteHost,
            },
          });
        }
        return Response.json({ ok: true });
      },
    });

    const service = new ProactiveProposalsService({
      clock,
      api,
      overlay: { setProposalOverlay: (ov) => overlays.push(ov) },
      arbiter: new ActiveProposalArbiter(),
      deviceId: () => "mac-wire-cross-site",
      userId: () => "user-wire-1",
      fallbackRect: () => muteCase.bridge_payload.anchorRect,
      publishPreview: () => undefined,
      chooseSavePath: async () => null,
      openExternal: async () => undefined,
      station: {
        state: async () => ({ preferences: [], choice: null, revision: 0 }),
        setPreference: async () => ({ preferences: [], choice: null, revision: 0 }),
        setChoice: async () => ({ preferences: [], choice: null, revision: 0 }),
        clearChoice: async () => ({ preferences: [], choice: null, revision: 0 }),
        recordConfirmation: async () => ({
          preferences: [],
          choice: null,
          revision: 0,
        }),
      },
      labels: () => proposalLabels("en"),
      isSiteMuted: (host) => muted.has(host),
      confirmSiteMute: (host) => void muted.add(host),
    });

    service.setAuthorization({ sessionId: "sess-wire-1", workspaceId: "ws-wire-1" });
    service.setEligibility({ soleMemberPersonal: true, automaticMessages: true });
    service.setFeatureEnabled(true);
    service.sensorRunning(true);

    // 1. Trigger on acme.feishu.cn
    service.focus({
      windowId: 48,
      url: "https://acme.feishu.cn/docx/doxcn111",
      pageOrigin: "https://acme.feishu.cn",
      frame: muteCase.bridge_payload.anchorRect,
      selectionBounds: null,
      localWriting: {
        bundleId: "com.google.Chrome",
        appName: "Chrome",
        title: "Q4 Roadmap",
        text: muteCase.trigger_request.local_writing.text,
        elementHash: 10,
        selectionMode: true,
      },
    });
    await clock.advanceTo(clock.now() + 2_000);
    await Promise.resolve();
    await Promise.resolve();
    expect(service.shownProposals).toHaveLength(1);
    const acmeItem = service.shownProposals[0]!;
    expect(acmeItem.siteHost).toBe("acme.feishu.cn");

    // 2. Mute acme.feishu.cn via proposalAction
    await service.onProposalAction({
      type: "proposalAction",
      action: "mute_site",
      itemId: acmeItem.id,
      mailKey: acmeItem.mailKey,
      siteHost: "acme.feishu.cn",
    });
    expect(muteCalls).toEqual([
      {
        workspace_id: "ws-wire-1",
        scope_key: "site_host:acme.feishu.cn",
        mode: "muted",
        label: "acme.feishu.cn",
      },
    ]);
    expect(muted.has("acme.feishu.cn")).toBe(true);
    expect(service.shownProposals).toHaveLength(0);

    // 2b. Re-focusing muted acme.feishu.cn is blocked on client and produces 0 new proposals
    service.focus({
      windowId: 48,
      url: "https://acme.feishu.cn/docx/doxcn112",
      pageOrigin: "https://acme.feishu.cn",
      frame: muteCase.bridge_payload.anchorRect,
      selectionBounds: null,
      localWriting: {
        bundleId: "com.google.Chrome",
        appName: "Chrome",
        title: "Q4 Roadmap",
        text: muteCase.mute_check!.same_host_request.local_writing.text,
        elementHash: 11,
        selectionMode: true,
      },
    });
    await clock.advanceTo(clock.now() + 2_000);
    await Promise.resolve();
    await Promise.resolve();
    expect(service.shownProposals).toHaveLength(0);

    // 3. Same-title doc on beta.feishu.cn is NOT muted and still triggers!
    service.focus({
      windowId: 49,
      url: "https://beta.feishu.cn/docx/doxcn222",
      pageOrigin: "https://beta.feishu.cn",
      frame: muteCase.bridge_payload.anchorRect,
      selectionBounds: null,
      localWriting: {
        bundleId: "com.google.Chrome",
        appName: "Chrome",
        title: "Q4 Roadmap",
        text: muteCase.mute_check!.other_host_request.local_writing.text,
        elementHash: 20,
        selectionMode: true,
      },
    });
    await clock.advanceTo(clock.now() + 2_000);
    await Promise.resolve();
    await Promise.resolve();
    expect(service.shownProposals).toHaveLength(1);
    expect(service.shownProposals[0]?.siteHost).toBe("beta.feishu.cn");
  });
});
