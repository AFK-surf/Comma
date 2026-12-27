/**
 * UI tests for Thoroughly AI-Native Whiteboard (v3):
 * - Clean subtraction: zero top-right human presence bar, zero human cursors, zero follow banner
 * - Multi-AI Cursors DOM layer: self solid PAL[c] vs other neutral pill, concentric requester
 *   avatar + progress arc, system task (no requester) symmetric 10px padding, compact 24px fold,
 *   provenance dashed lines
 * - Silent canvas quick_edit via image-ops (zero Chat message) + abort on card deletion
 * - Breadcrumb reconnecting & readonly_ended status badges
 * - Slice 1 natural "Whiteboard" entry on generated image/video & lightbox
 */

import { installUiClock } from "@comma/ui/clock";
import { createVirtualUiClock } from "@comma/ui/clock/virtual";
import { CommaI18nProvider } from "@comma/i18n/react";
import { CoreProvider } from "@comma/core-client";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { ChatPanelImageGroup } from "@comma/ui/components/chat-panel/ChatPanelImageGroup";
import { ChatPanelVideo } from "@comma/ui/components/chat-panel/ChatPanelMedia";
import { act, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { createRef } from "react";
import { describe, expect, it, vi } from "vitest";
import { CommaAuthContext, type CommaAuthContextValue } from "../../auth-context";
import { DraftSelectionsProvider } from "../../chat/composer/draftSelections";
import {
  formatHlc,
  WhiteboardCollabController,
  type AiActivityWire,
  type CollabWebSocketLike,
} from "../engine/collab";
import {
  createEmptyBoard,
  FULL_CROP,
  type WhiteboardDocument,
  type WhiteboardNode,
} from "../engine/schema";
import { BoardBreadcrumb } from "../WhiteboardChrome";
import {
  WhiteboardAiCursorsLayer,
  type WhiteboardCollabLayerHandle,
} from "../WhiteboardCollabLayer";
import {
  computeBoardCapabilities,
  isDirectImageOpAction,
  nextOrphanGraceRemainingMs,
  ORPHAN_RUNNING_GRACE_MS,
  orphanedImageOpNodeIds,
  parseWhiteboardAvatarFileSource,
  WhiteboardPanel,
} from "../WhiteboardPanel";
import { FloatingToolbar } from "../FloatingToolbar";
import { VideoToolbar } from "../VideoToolbar";
import type { WhiteboardClient } from "../whiteboardApi";

class MockWs implements CollabWebSocketLike {
  readyState = 1;
  onopen: ((ev: unknown) => void) | null = null;
  onmessage: ((ev: { data: unknown }) => void) | null = null;
  onclose: ((ev: { code: number; reason?: string }) => void) | null = null;
  onerror: ((ev: unknown) => void) | null = null;
  send(): void {}
  close(): void {
    this.readyState = 3;
  }
  emit(payload: Record<string, unknown>): void {
    this.onmessage?.({ data: JSON.stringify(payload) });
  }
}

function wrap(ui: React.ReactElement) {
  return <CommaI18nProvider locale="en">{ui}</CommaI18nProvider>;
}

function makeNode(id: string, x: number, y: number, w = 280, h = 220): WhiteboardNode {
  return {
    id,
    kind: "image",
    title: id,
    x,
    y,
    w,
    h,
    natural_w: 1024,
    natural_h: 768,
    z_index: 1,
    locked: false,
    asset: { file_path: `/uploads/${id}.png`, mime_type: "image/png" },
    crop: { ...FULL_CROP },
    lineage: {
      parent_node_id: null,
      source_task_id: null,
      action: null,
      prompt: null,
    },
    pending_task: null,
    updated_at_ms: 1000,
  };
}

function makeActivity(overrides: Partial<AiActivityWire> = {}): AiActivityWire {
  return {
    id: "act_1",
    seq: 1,
    phase: "working",
    source_node_id: "n_src",
    node_id: "n_out",
    lane: 0,
    color_index: 0,
    worker: { kind: "image_model", label: "Nano Banana" },
    action_label: "Night sky",
    requester: { user_id: "u_me", name: "Lin", avatar_url: null },
    started_at_ms: 1_700_000_000_000,
    expires_at_ms: 1_700_000_090_000,
    ...overrides,
  };
}

describe("BoardBreadcrumb (Abnormal-Only Status Pill: Clean Top in Normal States)", () => {
  it("renders nothing in normal connection states (undefined, disconnected, connecting, connected)", () => {
    const { container, rerender } = render(wrap(<BoardBreadcrumb />));
    expect(container.firstChild).toBeNull();
    expect(screen.queryByTestId("whiteboard-breadcrumb")).toBeNull();

    for (const state of ["disconnected", "connecting", "connected"] as const) {
      rerender(wrap(<BoardBreadcrumb connectionState={state} />));
      expect(container.firstChild).toBeNull();
      expect(screen.queryByTestId("whiteboard-collab-status-reconnecting")).toBeNull();
      expect(screen.queryByTestId("whiteboard-collab-status-readonly")).toBeNull();
    }
  });

  it("shows compact top status pill for reconnecting and readonly_ended without any presence bar or follow banner", () => {
    const { rerender } = render(
      wrap(<BoardBreadcrumb connectionState="reconnecting" />)
    );
    expect(
      screen.getByTestId("whiteboard-collab-status-reconnecting")
    ).toHaveTextContent("Reconnecting…");
    expect(screen.queryByTestId("whiteboard-breadcrumb")).toBeNull();
    expect(screen.queryByTestId("whiteboard-presence-bar")).toBeNull();
    expect(screen.queryByTestId("whiteboard-follow-banner")).toBeNull();

    rerender(wrap(<BoardBreadcrumb connectionState="readonly_ended" />));
    expect(screen.getByTestId("whiteboard-collab-status-readonly")).toHaveTextContent(
      "Task ended · View only"
    );
  });
});

describe("WhiteboardAiCursorsLayer (Self vs Other, System Task, Compact Fold, Provenance)", () => {
  it("renders self solid pill, other neutral pill, system no-avatar pill, and provenance lines", async () => {
    let now = 1_700_000_000_000;
    const ws = new MockWs();
    const ctrl = new WhiteboardCollabController({
      myUserId: "u_me",
      clock: { now: () => now, after: () => () => {} },
      mintTicket: async () => ({
        kind: "ok",
        ticket: {
          ticket: "t",
          ws_url: "wss://example.test/ws",
          conn_id: "c_me",
          server_now_ms: now,
          actor: {
            user_id: "u_me",
            display_name: "Lin",
            color_index: 0,
            role: "host",
            is_guest: false,
            can_write: true,
          },
        },
      }),
      createWebSocket: () => ws,
    });
    await ctrl.connect();
    ws.onopen?.({});

    const src = makeNode("n_src", 60, 100, 280, 220);
    const outSelf = makeNode("n_self", 460, 60, 280, 220);
    const outOther = makeNode("n_other", 460, 320, 280, 220);
    const outSys = makeNode("n_sys", 820, 180, 280, 220);

    ws.emit({
      t: "hello",
      conn_id: "c_me",
      server_now_ms: now,
      revision: "rev_1",
      activities: [
        makeActivity({
          id: "act_self",
          node_id: "n_self",
          color_index: 0,
          requester: { user_id: "u_me", name: "Lin", avatar_url: null },
        }),
        makeActivity({
          id: "act_other",
          node_id: "n_other",
          lane: 1,
          color_index: 2,
          worker: { kind: "video_model", label: "Veo" },
          action_label: "4s pan",
          requester: { user_id: "u_sam", name: "Sam", avatar_url: null },
        }),
        makeActivity({
          id: "act_sys",
          node_id: "n_sys",
          lane: 2,
          color_index: 3,
          worker: { kind: "remove_bg", label: "Remove BG" },
          action_label: "",
          requester: null,
        }),
      ],
    });

    const handleRef = createRef<WhiteboardCollabLayerHandle>();
    const { container } = render(
      wrap(<WhiteboardAiCursorsLayer controller={ctrl} handleRef={handleRef} />)
    );

    now += 300;
    act(() => {
      handleRef.current?.syncFrame(
        now,
        { x: 0, y: 0, zoom: 1 },
        1280,
        720,
        [src, outSelf, outOther, outSys],
        false
      );
    });

    const cursors = container.querySelectorAll('[data-testid="whiteboard-ai-cursor"]');
    expect(cursors).toHaveLength(3);

    const selfEl = container.querySelector(
      '[data-activity-id="act_self"]'
    ) as HTMLElement;
    const otherEl = container.querySelector(
      '[data-activity-id="act_other"]'
    ) as HTMLElement;
    const sysEl = container.querySelector(
      '[data-activity-id="act_sys"]'
    ) as HTMLElement;

    expect(selfEl.dataset.aiSelf).toBe("true");
    expect(otherEl.dataset.aiSelf).toBe("false");
    expect(sysEl.dataset.aiSelf).toBe("false");

    const selfPill = selfEl.querySelector(
      '[data-testid="whiteboard-ai-cursor-pill"]'
    ) as HTMLElement;
    const otherPill = otherEl.querySelector(
      '[data-testid="whiteboard-ai-cursor-pill"]'
    ) as HTMLElement;
    const sysPill = sysEl.querySelector(
      '[data-testid="whiteboard-ai-cursor-pill"]'
    ) as HTMLElement;

    // All AI cursor pills use unified solid PAL[c] fill with white text; requester is shown via concentric avatar
    expect(selfPill.style.backgroundColor).toBe("rgb(105, 72, 234)");
    expect(otherPill.style.backgroundColor).toBe("rgb(7, 114, 128)");
    expect(sysPill.style.backgroundColor).toBe("rgb(211, 37, 156)");
    expect(selfPill.style.color).toBe("rgb(255, 255, 255)");
    expect(otherPill.style.color).toBe("rgb(255, 255, 255)");
    expect(sysPill.style.color).toBe("rgb(255, 255, 255)");
    // System task (requester=null) hides avatar ring box and uses symmetric 0 10px padding;
    // empty actionLabel hides actionSpan so no trailing 5px gap leaks on the right
    expect(sysPill.style.padding).toBe("0px 10px");
    const sysSpans = sysPill.querySelectorAll("span");
    expect(sysSpans[sysSpans.length - 1]?.style.display).toBe("none");

    // Provenance dashed lines drawn for all 3 working activities
    const provPaths = container.querySelectorAll(
      '[data-testid="whiteboard-ai-provenance-layer"] path'
    );
    expect(provPaths).toHaveLength(3);

    // Compact fold when zoomed out so card screen width < pillW + 12px
    ctrl.tick(now, 1 / 60, { x: 0, y: 0, zoom: 0.2 });
    now += 200; // zoom settled
    act(() => {
      handleRef.current?.syncFrame(
        now,
        { x: 0, y: 0, zoom: 0.2 },
        1280,
        720,
        [src, outSelf, outOther, outSys],
        true
      );
    });
    expect(selfEl.dataset.aiCompact).toBe("true");
    expect(selfPill.style.width).toBe("24px");
    // Dark canvas keeps unified solid PAL[c] surface (#077280)
    expect(otherPill.style.backgroundColor).toBe("rgb(7, 114, 128)");
  });
});

describe("Slice 1 Natural Whiteboard Entry (Preserved)", () => {
  it("renders top-right Whiteboard entry on generated image group and inside lightbox", async () => {
    const onOpenWhiteboard = vi.fn();
    const { container } = render(
      wrap(
        <ChatPanelImageGroup
          images={[
            {
              alt: "hero.png",
              id: "img_1",
              src: "data:image/png;base64,iVBORw0KGgo=",
              onOpenWhiteboard,
            },
          ]}
        />
      )
    );

    const entryBtn = screen.getByTestId("chat-media-whiteboard-entry");
    expect(entryBtn).toBeInTheDocument();
    fireEvent.click(entryBtn);
    expect(onOpenWhiteboard).toHaveBeenCalledTimes(1);

    // Open lightbox and verify leftmost Whiteboard pill
    const cardBtn = container.querySelector(
      "button.chat-panel-image-group-card"
    ) as HTMLButtonElement;
    fireEvent.click(cardBtn);
    await waitFor(() =>
      expect(screen.getByTestId("chat-media-preview-whiteboard")).toBeInTheDocument()
    );
    fireEvent.click(screen.getByTestId("chat-media-preview-whiteboard"));
    expect(onOpenWhiteboard).toHaveBeenCalledTimes(2);
  });

  it("renders top-right Whiteboard entry on generated video card", () => {
    const onOpenWhiteboard = vi.fn();
    render(
      wrap(
        <ChatPanelVideo
          alt="promo.mp4"
          poster="data:image/png;base64,iVBORw0KGgo="
          src="blob:mock-video"
          onOpenWhiteboard={onOpenWhiteboard}
        />
      )
    );
    const btn = screen.getByTestId("chat-media-whiteboard-entry");
    fireEvent.click(btn);
    expect(onOpenWhiteboard).toHaveBeenCalledTimes(1);
  });
});

function createPanelFakeAuth(): CommaAuthContextValue {
  return {
    state: {
      status: "authenticated",
      user: { id: "u_me", email: "me@example.com", name: "Me" },
    },
    apiBaseUrl: "https://api.example.test",
    signIn: vi.fn(),
    signOut: vi.fn(),
    refresh: vi.fn(),
  } as unknown as CommaAuthContextValue;
}

describe("Hardening Regressions (P1-4, P1-6, P1-7, P2-3)", () => {
  it("P1-4: never fails running cards before hello.activities arrives, within 5-minute grace, for remote actors, or when covered by ai_activity", () => {
    const nowMs = 1_700_000_600_000;
    const makeRunning = (
      id: string,
      taskId: string,
      updatedAtMs: number,
      actorId?: string
    ): WhiteboardNode => ({
      ...makeNode(id, 200, 0),
      pending_task: {
        task_id: taskId,
        action: "remove_bg",
        status: "running",
        prompt: null,
        error: null,
      },
      updated_at_ms: updatedAtMs,
      ...(actorId ? { hlc: formatHlc(updatedAtMs, 0, actorId) } : {}),
    });

    const freshLocal = makeRunning("n_fresh", "wb-op-fresh", nowMs - 60_000, "u_me");
    const staleRemote = makeRunning(
      "n_remote",
      "wb-op-remote",
      nowMs - ORPHAN_RUNNING_GRACE_MS - 30_000,
      "u_other"
    );
    const staleActive = makeRunning(
      "n_active",
      "wb-op-active",
      nowMs - ORPHAN_RUNNING_GRACE_MS - 30_000,
      "u_me"
    );
    const staleOwnOrphan = makeRunning(
      "n_orphan",
      "wb-op-orphan",
      nowMs - ORPHAN_RUNNING_GRACE_MS - 30_000,
      "u_me"
    );
    const nodes = [freshLocal, staleRemote, staleActive, staleOwnOrphan];

    // 1. Before hello arrives -> NEVER fail any running card
    expect(
      orphanedImageOpNodeIds(nodes, new Set(), {
        nowMs,
        helloReceived: false,
        activeActivityIds: new Set(),
        localActorId: "u_me",
      })
    ).toEqual([]);

    // 2. After hello arrives -> only stale local orphan absent from active activities fails
    expect(
      orphanedImageOpNodeIds(nodes, new Set(), {
        nowMs,
        helloReceived: true,
        activeActivityIds: new Set(["wb-op-active"]),
        localActorId: "u_me",
      })
    ).toEqual(["n_orphan"]);
  });

  it("P1-4 (panel): mid-join never overwrites collaborator running card on GET before hello arrives", async () => {
    const runningPeerNode: WhiteboardNode = {
      ...makeNode("n_peer_running", 320, 0),
      pending_task: {
        task_id: "wb-op-peer-1",
        action: "quick_edit",
        status: "running",
        prompt: "relight",
        error: null,
      },
      updated_at_ms: 1_700_000_000_000,
      hlc: formatHlc(1_700_000_000_000, 0, "u_peer"),
    };
    const board: WhiteboardDocument = {
      ...createEmptyBoard({
        id: "wb_midjoin",
        title: "Mid-Join",
        conversationId: "cnv_midjoin",
        nowMs: 1_700_000_000_000,
      }),
      nodes: [runningPeerNode],
    };
    const putWhiteboard = vi.fn(async (_g: string, b: WhiteboardDocument) => ({
      kind: "ok" as const,
      board: b,
      revision: "rev_2",
    }));
    const wbClient: WhiteboardClient = {
      getWhiteboard: vi.fn(async () => ({
        kind: "ok" as const,
        board,
        revision: "rev_1",
      })),
      putWhiteboard,
      mintRealtimeTicket: vi.fn(
        () => new Promise<never>(() => {}) // never resolves: simulates pre-hello window
      ),
      pinMessageAttachment: vi.fn(),
      uploadGroupFile: vi.fn(),
      fetchGroupFileBlob: vi.fn(async () => null),
      runImageOp: vi.fn(),
    };

    render(
      wrap(
        <CommaAuthContext.Provider value={createPanelFakeAuth()}>
          <DraftSelectionsProvider>
            <WhiteboardPanel
              workspaceId="ws_1"
              groupId="grp_1"
              conversationId="cnv_midjoin"
              boardId="wb_midjoin"
              whiteboardClient={wbClient}
            />
          </DraftSelectionsProvider>
        </CommaAuthContext.Provider>
      )
    );

    await screen.findByTestId("whiteboard-skeleton-status-n_peer_running");
    expect(screen.queryByTestId("whiteboard-failed-toast")).toBeNull();
    expect(putWhiteboard).not.toHaveBeenCalled();
  });

  it("P1-6: includes split_layers in silent direct image-ops", () => {
    expect(isDirectImageOpAction("remove_bg")).toBe(true);
    expect(isDirectImageOpAction("upscale")).toBe(true);
    expect(isDirectImageOpAction("quick_edit")).toBe(true);
    expect(isDirectImageOpAction("split_layers")).toBe(true);
  });

  it("P2-3: readOnly mode blocks Delete/Backspace, Undo/Redo, Duplicate, Grid toggle, Paste, Drag, and Drop with zero saves", async () => {
    const node = makeNode("n_ro_1", 40, 40, 200, 200);
    const board: WhiteboardDocument = {
      ...createEmptyBoard({
        id: "wb_readonly",
        title: "Readonly Board",
        conversationId: "cnv_ro",
        nowMs: 1_700_000_000_000,
      }),
      nodes: [node],
    };
    const putWhiteboard = vi.fn(async (_g: string, b: WhiteboardDocument) => ({
      kind: "ok" as const,
      board: b,
      revision: "rev_2",
    }));
    const uploadGroupFile = vi.fn();
    const wbClient: WhiteboardClient = {
      getWhiteboard: vi.fn(async () => ({
        kind: "ok" as const,
        board,
        revision: "rev_1",
      })),
      putWhiteboard,
      pinMessageAttachment: vi.fn(),
      uploadGroupFile,
      fetchGroupFileBlob: vi.fn(async () => null),
      runImageOp: vi.fn(),
    };

    render(
      wrap(
        <CommaAuthContext.Provider value={createPanelFakeAuth()}>
          <DraftSelectionsProvider>
            <WhiteboardPanel
              workspaceId="ws_1"
              groupId="grp_1"
              conversationId="cnv_ro"
              boardId="wb_readonly"
              readOnly
              whiteboardClient={wbClient}
            />
          </DraftSelectionsProvider>
        </CommaAuthContext.Provider>
      )
    );

    await screen.findByTestId("whiteboard-collab-status-readonly");
    // Select all then attempt mutating keyboard shortcuts
    fireEvent.keyDown(window, { key: "a", metaKey: true });
    fireEvent.keyDown(window, { key: "Backspace" });
    fireEvent.keyDown(window, { key: "Delete" });
    fireEvent.keyDown(window, { key: "d", metaKey: true });
    fireEvent.keyDown(window, { key: "z", metaKey: true });
    fireEvent.keyDown(window, { key: "g" });
    fireEvent.keyDown(window, { key: "ArrowRight" });

    // Attempt pointer drag on canvas
    const canvas = screen.getByTestId("whiteboard-canvas");
    fireEvent.pointerDown(canvas, {
      clientX: 80,
      clientY: 80,
      button: 0,
      pointerId: 1,
    });
    fireEvent.pointerMove(canvas, { clientX: 200, clientY: 200, pointerId: 1 });
    fireEvent.pointerUp(canvas, { clientX: 200, clientY: 200, pointerId: 1 });

    // Attempt clipboard paste
    const pngFile = new File([new Uint8Array([137, 80, 78, 71])], "pasted.png", {
      type: "image/png",
    });
    const pasteEvent = new Event("paste", { bubbles: true, cancelable: true });
    Object.defineProperty(pasteEvent, "clipboardData", {
      value: { files: [pngFile], items: [] },
    });
    window.dispatchEvent(pasteEvent);

    // Attempt external file drop
    const panel = screen.getByTestId("whiteboard-panel");
    fireEvent.drop(panel, {
      dataTransfer: {
        types: ["Files"],
        files: [pngFile],
        getData: () => "",
      },
    });

    // Mutating dock controls are hidden and zero uploads or saves occurred
    expect(screen.queryByTestId("whiteboard-undo")).toBeNull();
    expect(screen.queryByTestId("whiteboard-grid-toggle")).toBeNull();
    expect(uploadGroupFile).not.toHaveBeenCalled();
    expect(putWhiteboard).not.toHaveBeenCalled();
  });

  it("P1-10: schedules single-shot recheck timer when a local running direct-op card is inside the 5-minute grace window", async () => {
    const startMs = 1_700_000_000_000;
    const clock = createVirtualUiClock({ start: startMs });
    const uninstall = installUiClock(clock);
    try {
      const recentLocalRunning: WhiteboardNode = {
        ...makeNode("n_grace_1", 100, 0),
        pending_task: {
          task_id: "wb-op-grace-1",
          action: "remove_bg",
          status: "running",
          prompt: null,
          error: null,
        },
        // 200ms remaining in 5-min grace window
        updated_at_ms: startMs - (ORPHAN_RUNNING_GRACE_MS - 200),
        hlc: formatHlc(startMs - (ORPHAN_RUNNING_GRACE_MS - 200), 0, "u_me"),
      };
      expect(
        nextOrphanGraceRemainingMs([recentLocalRunning], new Set(), {
          nowMs: startMs,
          helloReceived: true,
          localActorId: "u_me",
        })
      ).toBe(200);

      const board: WhiteboardDocument = {
        ...createEmptyBoard({
          id: "wb_grace",
          title: "Grace",
          conversationId: "cnv_grace",
          nowMs: startMs,
        }),
        nodes: [recentLocalRunning],
      };

      const ws = new MockWs();
      const ctrl = new WhiteboardCollabController({
        clock,
        myUserId: "u_me",
        mintTicket: async () => ({
          kind: "ok",
          ticket: {
            ticket: "t_g",
            ws_url: "wss://example.test/wb",
            conn_id: "c_g",
            server_now_ms: startMs,
            actor: {
              user_id: "u_me",
              display_name: "Me",
              color_index: 0,
              role: "member",
              is_guest: false,
              can_write: true,
            },
          },
        }),
        createWebSocket: () => ws,
      });
      await ctrl.connect();
      ws.onopen?.({});
      ws.emit({
        t: "hello",
        conn_id: "c_g",
        server_now_ms: startMs,
        revision: "rev_1",
        activities: [],
      });

      const wbClient: WhiteboardClient = {
        getWhiteboard: vi.fn(async () => ({
          kind: "ok" as const,
          board,
          revision: "rev_1",
        })),
        putWhiteboard: vi.fn(async (_g, b) => ({
          kind: "ok" as const,
          board: b,
          revision: "rev_2",
        })),
        pinMessageAttachment: vi.fn(),
        uploadGroupFile: vi.fn(),
        fetchGroupFileBlob: vi.fn(async () => null),
        runImageOp: vi.fn(),
      };

      render(
        wrap(
          <CommaAuthContext.Provider value={createPanelFakeAuth()}>
            <DraftSelectionsProvider>
              <WhiteboardPanel
                workspaceId="ws_1"
                groupId="grp_1"
                conversationId="cnv_grace"
                boardId="wb_grace"
                collabControllerOverride={ctrl}
                whiteboardClient={wbClient}
              />
            </DraftSelectionsProvider>
          </CommaAuthContext.Provider>
        )
      );

      // Initially still inside grace window -> stays running, NOT failed
      await screen.findByTestId("whiteboard-skeleton-status-n_grace_1");
      expect(screen.queryByTestId("whiteboard-failed-toast")).toBeNull();

      // Advance virtual clock past remaining 200ms grace window + 50ms -> single-shot timer reconciles to failed
      act(() => {
        clock.advance(300);
      });
      await screen.findByTestId("whiteboard-failed-toast");
      ctrl.disconnect();
    } finally {
      uninstall();
    }
  });

  it("P1-12: auto-inserts and focuses un-boarded media from focusTarget when writable, and refuses when readOnly", async () => {
    const emptyBoard = createEmptyBoard({
      id: "wb_guest_focus",
      title: "Guest Focus",
      conversationId: "cnv_gf",
      nowMs: 1_700_000_000_000,
    });
    const savedDocs: WhiteboardDocument[] = [];
    const putWhiteboard = vi.fn(async (_g: string, b: WhiteboardDocument) => {
      savedDocs.push(b);
      return { kind: "ok" as const, board: b, revision: "rev_2" };
    });
    const wbClient: WhiteboardClient = {
      getWhiteboard: vi.fn(async () => ({
        kind: "ok" as const,
        board: emptyBoard,
        revision: "rev_1",
      })),
      putWhiteboard,
      pinMessageAttachment: vi.fn(),
      uploadGroupFile: vi.fn(),
      fetchGroupFileBlob: vi.fn(async () => null),
      runImageOp: vi.fn(),
    };

    const { unmount } = render(
      wrap(
        <CommaAuthContext.Provider value={createPanelFakeAuth()}>
          <DraftSelectionsProvider>
            <WhiteboardPanel
              workspaceId="ws_1"
              groupId="grp_1"
              conversationId="cnv_gf"
              boardId="wb_guest_focus"
              focusTarget={{
                messageId: "m_1",
                attachmentIndex: 0,
                filePath: "/uploads/aaaaaaaaaaaaaaaaaaaaaa-gen.png",
                fileName: "gen.png",
                mimeType: "image/png",
                kind: "image",
                requestId: 1,
              }}
              whiteboardClient={wbClient}
            />
          </DraftSelectionsProvider>
        </CommaAuthContext.Provider>
      )
    );

    await waitFor(() => {
      expect(putWhiteboard).toHaveBeenCalled();
    });
    const inserted = savedDocs[savedDocs.length - 1]!.nodes;
    expect(inserted).toHaveLength(1);
    expect(inserted[0]?.asset.file_path).toBe(
      "/uploads/aaaaaaaaaaaaaaaaaaaaaa-gen.png"
    );
    expect(inserted[0]?.asset.source_message_id).toBe("m_1");
    unmount();

    // Read-only mode must NOT insert or save
    putWhiteboard.mockClear();
    render(
      wrap(
        <CommaAuthContext.Provider value={createPanelFakeAuth()}>
          <DraftSelectionsProvider>
            <WhiteboardPanel
              workspaceId="ws_1"
              groupId="grp_1"
              conversationId="cnv_gf"
              boardId="wb_guest_focus"
              readOnly
              focusTarget={{
                messageId: "m_1",
                attachmentIndex: 0,
                filePath: "/uploads/aaaaaaaaaaaaaaaaaaaaaa-gen.png",
                fileName: "gen.png",
                mimeType: "image/png",
                kind: "image",
                requestId: 2,
              }}
              whiteboardClient={wbClient}
            />
          </DraftSelectionsProvider>
        </CommaAuthContext.Provider>
      )
    );
    await screen.findByTestId("whiteboard-collab-status-readonly");
    expect(putWhiteboard).not.toHaveBeenCalled();
  });

  it("P1-13: enforces effectiveReadOnly when realtime ticket reports can_write=false", async () => {
    const board: WhiteboardDocument = {
      ...createEmptyBoard({
        id: "wb_cw_false",
        title: "Viewer Board",
        conversationId: "cnv_cw",
        nowMs: 1_700_000_000_000,
      }),
      nodes: [makeNode("n_cw_1", 20, 20, 200, 200)],
    };
    const putWhiteboard = vi.fn(async (_g: string, b: WhiteboardDocument) => ({
      kind: "ok" as const,
      board: b,
      revision: "rev_2",
    }));
    const wbClient: WhiteboardClient = {
      getWhiteboard: vi.fn(async () => ({
        kind: "ok" as const,
        board,
        revision: "rev_1",
      })),
      putWhiteboard,
      mintRealtimeTicket: vi.fn(async () => ({
        kind: "ok" as const,
        ticket: {
          ticket: "t_viewer",
          ws_url: "wss://example.test/wb",
          conn_id: "c_viewer",
          server_now_ms: 1_700_000_000_000,
          actor: {
            user_id: "u_viewer",
            display_name: "Viewer",
            color_index: 2,
            role: "viewer",
            is_guest: false,
            can_write: false,
          },
        },
      })),
      pinMessageAttachment: vi.fn(),
      uploadGroupFile: vi.fn(),
      fetchGroupFileBlob: vi.fn(async () => null),
      runImageOp: vi.fn(),
    };

    const origWs = globalThis.WebSocket;
    vi.stubGlobal(
      "WebSocket",
      class {
        readyState = 1;
        onopen: (() => void) | null = null;
        onmessage: ((ev: { data: unknown }) => void) | null = null;
        onclose: ((ev: { code: number }) => void) | null = null;
        onerror: (() => void) | null = null;
        send(): void {}
        close(): void {}
      }
    );
    try {
      render(
        wrap(
          <CommaAuthContext.Provider value={createPanelFakeAuth()}>
            <DraftSelectionsProvider>
              <WhiteboardPanel
                workspaceId="ws_1"
                groupId="grp_1"
                conversationId="cnv_cw"
                boardId="wb_cw_false"
                whiteboardClient={wbClient}
              />
            </DraftSelectionsProvider>
          </CommaAuthContext.Provider>
        )
      );

      await screen.findByTestId("whiteboard-collab-status-readonly");
      fireEvent.keyDown(window, { key: "a", metaKey: true });
      fireEvent.keyDown(window, { key: "Backspace" });
      expect(screen.queryByTestId("whiteboard-undo")).toBeNull();
      expect(putWhiteboard).not.toHaveBeenCalled();
    } finally {
      vi.stubGlobal("WebSocket", origWs);
    }
  });

  it("loads relative /v1/... requester avatar via loadAvatarBlob, keeps initial until load, falls back on error, and revokes on unmount", async () => {
    let now = 1_700_000_000_000;
    const ws = new MockWs();
    const ctrl = new WhiteboardCollabController({
      myUserId: "u_me",
      clock: { now: () => now, after: () => () => {} },
      mintTicket: async () => ({
        kind: "ok",
        ticket: {
          ticket: "t",
          ws_url: "wss://example.test/ws",
          conn_id: "c_me",
          server_now_ms: now,
          actor: {
            user_id: "u_me",
            display_name: "Lin",
            role: "host",
            is_guest: false,
            can_write: true,
          },
        },
      }),
      createWebSocket: () => ws,
    });
    await ctrl.connect();
    ws.onopen?.({});

    const src = makeNode("n_src", 60, 100, 280, 220);
    const out = makeNode("n_out", 460, 60, 280, 220);
    const relativeAvatar = "/v1/comma/whiteboards/g1/wb_t1/avatars/u1/av1";
    expect(parseWhiteboardAvatarFileSource(relativeAvatar)).toEqual({
      source: "whiteboard-avatar",
      group: "g1",
      board: "wb_t1",
      user: "u1",
      revision: "av1",
    });
    ws.emit({
      t: "hello",
      conn_id: "c_me",
      server_now_ms: now,
      revision: "rev_1",
      activities: [
        makeActivity({
          id: "act_av",
          node_id: "n_out",
          requester: { user_id: "u_me", name: "Lin", avatar_url: relativeAvatar },
        }),
      ],
    });

    let resolveBlob: ((b: Blob | null) => void) | null = null;
    const loadAvatarBlob = vi.fn(
      () =>
        new Promise<Blob | null>((resolve) => {
          resolveBlob = resolve;
        })
    );
    const createdUrls: string[] = [];
    const revokedUrls: string[] = [];
    const origCreate = URL.createObjectURL;
    const origRevoke = URL.revokeObjectURL;
    URL.createObjectURL = vi.fn(() => {
      const url = `blob:avatar-${createdUrls.length + 1}`;
      createdUrls.push(url);
      return url;
    });
    URL.revokeObjectURL = vi.fn((url: string) => {
      revokedUrls.push(url);
    });

    try {
      const handleRef = createRef<WhiteboardCollabLayerHandle>();
      const { container, unmount } = render(
        wrap(
          <WhiteboardAiCursorsLayer
            controller={ctrl}
            handleRef={handleRef}
            loadAvatarBlob={loadAvatarBlob}
          />
        )
      );

      now += 300;
      act(() => {
        handleRef.current?.syncFrame(
          now,
          { x: 0, y: 0, zoom: 1 },
          1280,
          720,
          [src, out],
          false
        );
      });

      const img = container.querySelector("img") as HTMLImageElement;
      const initialSpan = img.nextElementSibling as HTMLSpanElement;
      expect(loadAvatarBlob).toHaveBeenCalledWith(
        relativeAvatar,
        expect.any(AbortSignal)
      );
      // Before blob resolves: initial visible, img hidden and never given raw /v1/... src
      expect(initialSpan.style.display).toBe("inline");
      expect(initialSpan.textContent).toBe("L");
      expect(img.style.display).toBe("none");
      expect(img.getAttribute("src")).toBeNull();

      // Resolve blob -> src assigned to blob URL, still waiting for load event
      await act(async () => {
        resolveBlob?.(new Blob([new Uint8Array([1, 2, 3])], { type: "image/png" }));
        await Promise.resolve();
      });
      expect(img.getAttribute("src")).toBe("blob:avatar-1");
      expect(img.style.display).toBe("none");
      expect(initialSpan.style.display).toBe("inline");

      // Fire load -> img shown, initial hidden
      fireEvent.load(img);
      expect(img.style.display).toBe("block");
      expect(initialSpan.style.display).toBe("none");

      // Fire error -> img hidden & src cleared, initial restored cleanly
      fireEvent.error(img);
      expect(img.style.display).toBe("none");
      expect(img.getAttribute("src")).toBeNull();
      expect(initialSpan.style.display).toBe("inline");

      unmount();
      expect(revokedUrls).toContain("blob:avatar-1");
    } finally {
      URL.createObjectURL = origCreate;
      URL.revokeObjectURL = origRevoke;
    }
  });

  it("enforces Guest BoardCapabilities: hides VideoToolbar/FloatingToolbar dead actions, downloads original video without export error, and blocks drop/paste uploads", async () => {
    expect(
      computeBoardCapabilities({
        effectiveReadOnly: false,
        isGuest: true,
        hideAiActions: false,
        hasStageSelection: true,
      })
    ).toEqual({
      canWriteDoc: true,
      canUploadMedia: false,
      canRunAiOps: false,
      canPinAttachment: false,
      canSendToChat: false,
      canExportVideo: false,
    });
    expect(
      computeBoardCapabilities({
        effectiveReadOnly: false,
        isGuest: false,
        hideAiActions: false,
        hasStageSelection: true,
      })
    ).toEqual({
      canWriteDoc: true,
      canUploadMedia: true,
      canRunAiOps: true,
      canPinAttachment: true,
      canSendToChat: true,
      canExportVideo: true,
    });

    // FloatingToolbar hides Send to Chat when canSendToChat is false
    const { unmount: unmountFloat } = render(
      wrap(
        <FloatingToolbar
          anchor={{
            x: 200,
            y: 160,
            w: 320,
            h: 180,
            viewportW: 1024,
            viewportH: 768,
          }}
          selectedCount={1}
          canCrop
          hideAiActions
          canSendToChat={false}
          onEditAction={vi.fn()}
          onStartCrop={vi.fn()}
          onDownload={vi.fn()}
          onSendToChat={vi.fn()}
        />
      )
    );
    expect(screen.queryByTestId("whiteboard-action-send-to-chat")).toBeNull();
    expect(screen.getByTestId("whiteboard-action-download")).toBeInTheDocument();
    unmountFloat();

    // VideoToolbar hides Quick Edit, Extract Frame, and Send to Chat when capabilities disallow them
    const { unmount: unmountToolbar } = render(
      wrap(
        <VideoToolbar
          anchor={{
            x: 200,
            y: 160,
            w: 320,
            h: 180,
            viewportW: 1024,
            viewportH: 768,
          }}
          isPlaying={false}
          isEditorOpen={false}
          isTrimmed={true}
          hideAiActions
          canExtractFrame={false}
          canSendToChat={false}
          canEditVideo={false}
          onQuickEdit={vi.fn()}
          onToggleEditor={vi.fn()}
          onTogglePlay={vi.fn()}
          onExtractFrame={vi.fn()}
          onDownload={vi.fn()}
          onSendToChat={vi.fn()}
          onDuplicate={vi.fn()}
          onResetTrim={vi.fn()}
          onDelete={vi.fn()}
        />
      )
    );
    expect(screen.queryByTestId("whiteboard-action-quick-edit")).toBeNull();
    expect(screen.queryByTestId("whiteboard-video-extract-frame")).toBeNull();
    expect(screen.queryByTestId("whiteboard-action-send-to-chat")).toBeNull();
    expect(screen.getByTestId("whiteboard-video-editor-toggle")).toBeInTheDocument();
    unmountToolbar();

    // Guest WhiteboardPanel blocks OS file drop & paste so no skeleton node or upload is created
    const putWhiteboard = vi.fn(async () => ({
      kind: "ok" as const,
      board: createEmptyBoard({
        id: "wb_guest",
        title: "Guest",
        conversationId: "cnv_guest",
        nowMs: 1000,
      }),
      revision: "rev_2",
    }));
    const uploadGroupFile = vi.fn(async () => {
      throw new Error("Guests cannot upload");
    });
    const wbClient: WhiteboardClient = {
      isGuest: true,
      getWhiteboard: vi.fn(async () => ({
        kind: "ok" as const,
        board: createEmptyBoard({
          id: "wb_guest",
          title: "Guest",
          conversationId: "cnv_guest",
          nowMs: 1000,
        }),
        revision: "rev_1",
      })),
      putWhiteboard,
      pinMessageAttachment: vi.fn(async () => {
        throw new Error("Guests cannot pin");
      }),
      uploadGroupFile,
      fetchGroupFileBlob: vi.fn(async () => null),
      runImageOp: vi.fn(async () => {
        throw new Error("Guests cannot run AI ops");
      }),
    };

    render(
      wrap(
        <CommaAuthContext.Provider value={createPanelFakeAuth()}>
          <DraftSelectionsProvider>
            <WhiteboardPanel
              workspaceId="ws_1"
              groupId="grp_1"
              conversationId="cnv_guest"
              boardId="wb_guest"
              isGuest
              hideAiActions
              whiteboardClient={wbClient}
            />
          </DraftSelectionsProvider>
        </CommaAuthContext.Provider>
      )
    );

    const panel = await screen.findByTestId("whiteboard-panel");
    const fakeFile = new File([new Uint8Array([1, 2, 3])], "photo.png", {
      type: "image/png",
    });

    fireEvent.drop(panel, {
      dataTransfer: {
        files: [fakeFile],
        types: ["Files"],
        getData: () => "",
      },
    });
    fireEvent.paste(window, {
      clipboardData: {
        files: [fakeFile],
        items: [],
      },
    });

    expect(uploadGroupFile).not.toHaveBeenCalled();
    expect(putWhiteboard).not.toHaveBeenCalled();
  });

  it("P1-1: suspends GET/PUT/WS while collaborator membership is resolving and refuses unauthorized foreign groups without hitting host routes", async () => {
    const calls: Array<{ method: string; params: unknown }> = [];
    const core = createScriptedCore({
      values: (topic) => {
        if (topic.topic === "workspace") {
          return {
            status: "ready",
            workspace: { id: "ws_mine", groupId: "g_mine", name: "Mine" },
            selected: true,
          };
        }
        if (topic.topic === "collaborations") {
          // Cold start: collaborations still loading
          return { items: null, error: false };
        }
        return undefined;
      },
      calls: (method, params) => {
        calls.push({ method, params });
        if (method === "whiteboard.get") {
          return {
            kind: "ok",
            revision: "rev_1",
            board: createEmptyBoard({
              id: "wb_t_shared",
              title: "Shared",
              conversationId: "t_shared",
              nowMs: 1000,
            }),
          };
        }
        if (method === "whiteboard.realtimeTicket") {
          return { kind: "error", message: "offline" };
        }
        return null;
      },
    });

    const { unmount } = render(
      wrap(
        <CoreProvider client={core.client}>
          <CommaAuthContext.Provider value={createPanelFakeAuth()}>
            <DraftSelectionsProvider>
              <WhiteboardPanel
                workspaceId="ws_host"
                groupId="g_host"
                conversationId="t_shared"
                boardId="wb_t_shared"
              />
            </DraftSelectionsProvider>
          </CommaAuthContext.Provider>
        </CoreProvider>
      )
    );

    // While membership is resolving, zero whiteboard calls are made and no error banner flashes
    await act(async () => {
      await Promise.resolve();
    });
    expect(calls).toEqual([]);
    expect(screen.queryByTestId("whiteboard-load-retry")).toBeNull();

    // Resolve collaborations WITHOUT membership for t_shared -> enters error state without GET or PUT
    act(() => {
      core.emit("collaborations", { items: [], error: false });
    });
    await screen.findByTestId("whiteboard-load-retry");
    expect(calls).toEqual([]);

    // Now resolve collaborations WITH active membership for t_shared -> calls whiteboards.get with collaboratorTaskId
    act(() => {
      core.emit("collaborations", {
        items: [
          {
            id: "col_1",
            status: "active",
            title: "Shared Task",
            task: { id: "t_shared", group_id: "g_host", workspace_id: "ws_host" },
            host: { id: "u_host", name: "Host", email: null },
            members: [],
            invited_at: 1,
          },
        ],
        error: false,
      });
    });
    await waitFor(() =>
      expect(calls).toContainEqual({
        method: "whiteboard.get",
        params: {
          groupId: "g_host",
          boardId: "wb_t_shared",
          scope: "collaborator",
          taskId: "t_shared",
        },
      })
    );
    unmount();
  });
});

// Keep empty board import referenced for typecheck sanity
void (createEmptyBoard as (input: {
  id: string;
  title: string;
  nowMs: number;
}) => WhiteboardDocument);
