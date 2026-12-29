import {
  act,
  cleanup,
  fireEvent,
  render,
  screen,
  waitFor,
  within,
} from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";
import type { CommaConversation } from "@comma/core/api-schemas";
import { CommaI18nProvider } from "@comma/i18n/react";
import { toast } from "@comma/ui/components/toast";
import { TaskDetailsPanel } from "../../chat/tasks/TaskDetailsPanel";
import {
  useMediaContextMenu,
  type MediaMenuSource,
} from "../../file-preview/useMediaContextMenu";
import {
  createEmptyBoard,
  FULL_CROP,
  type WhiteboardDocument,
  type WhiteboardNode,
} from "../engine/schema";
import type { WhiteboardClient } from "../whiteboardApi";
import { WhiteboardPanel } from "../WhiteboardPanel";
import {
  clearLoadedWhiteboardMediaKeys,
  enqueueIncomingWhiteboardBatch,
  getLoadedWhiteboardIndex,
  isMediaSourceOnLoadedWhiteboard,
} from "../whiteboardStore";
import { labelsCore } from "../../../test/labelsCore";

vi.mock("../../chat/ChatProvider", () => ({
  useChatRegistry: () => ({
    retain: () => ({
      channel: {
        getSnapshot: () => ({ messages: [], status: "ready" }),
        subscribe: () => () => {},
      },
      release: () => {},
    }),
  }),
  useOptionalChatRegistry: () => ({
    retain: () => ({
      channel: {
        getSnapshot: () => ({ messages: [], status: "ready" }),
        subscribe: () => () => {},
      },
      release: () => {},
    }),
  }),
}));

const BASE_TS = 1_798_218_202_000;

afterEach(() => {
  cleanup();
  toast.dismiss();
  localStorage.clear();
  clearLoadedWhiteboardMediaKeys("grp_w2", "wb_w2");
  clearLoadedWhiteboardMediaKeys("grp_w2", "wb_ctx");
  clearLoadedWhiteboardMediaKeys("grp_w2", "wb_ro");
  clearLoadedWhiteboardMediaKeys("grp_w2", "wb_kbd");
});

function makeNode(overrides: Partial<WhiteboardNode> & { id: string }): WhiteboardNode {
  return {
    kind: "image",
    title: overrides.id,
    x: 20,
    y: 20,
    w: 200,
    h: 160,
    natural_w: 800,
    natural_h: 640,
    z_index: 0,
    locked: false,
    asset: {
      file_path: `/uploads/${"a".repeat(22)}-${overrides.id}.png`,
      mime_type: "image/png",
      source_conversation_id: "cnv_task",
      source_message_id: `msg_${overrides.id}`,
      source_attachment_index: 0,
    },
    crop: { ...FULL_CROP },
    lineage: {
      parent_node_id: null,
      source_task_id: null,
      action: null,
      prompt: null,
    },
    pending_task: null,
    updated_at_ms: BASE_TS,
    ...overrides,
  };
}

function makeFakeClient(initialBoard: WhiteboardDocument): {
  client: WhiteboardClient;
  putCalls: WhiteboardDocument[];
} {
  let stored: WhiteboardDocument = structuredClone(initialBoard);
  let rev = 1;
  const putCalls: WhiteboardDocument[] = [];
  const client: WhiteboardClient = {
    async getWhiteboard() {
      return { kind: "ok", board: structuredClone(stored), revision: `rev-${rev}` };
    },
    async putWhiteboard(_groupId, board) {
      rev += 1;
      stored = structuredClone(board);
      putCalls.push(structuredClone(board));
      return { kind: "ok", board: stored, revision: `rev-${rev}` };
    },
    async pinMessageAttachment() {
      return {
        path: `/uploads/${"p".repeat(22)}-pinned.png`,
        name: "pinned.png",
        size: 128,
      };
    },
    async uploadGroupFile() {
      return {
        path: `/uploads/${"u".repeat(22)}-up.png`,
        name: "up.png",
        size: 128,
      };
    },
    async fetchGroupFileBlob() {
      return new Blob(["img"], { type: "image/png" });
    },
    async runImageOp() {
      return {
        file_path: `/uploads/${"o".repeat(22)}-op.png`,
        mime_type: "image/png",
        name: "op.png",
      };
    },
  };
  return { client, putCalls };
}

describe("TaskDetailsPanel Whiteboard section", () => {
  const conversation = {
    group_id: "grp_panel",
    id: "cnv_task_wb",
    kind: "agent_task",
    labels: [],
    status: "running",
    title: "Design task",
  } as unknown as CommaConversation;

  function renderTaskPanel(props: Partial<Parameters<typeof TaskDetailsPanel>[0]>) {
    const labels = labelsCore();
    return render(
      <CommaI18nProvider locale="en">
        <TaskDetailsPanel
          conversation={conversation}
          groupId="grp_panel"
          open
          {...props}
        />
      </CommaI18nProvider>,
      { wrapper: labels.wrapper }
    );
  }

  it("hides the Whiteboard section on pure-text tasks with no board nodes", () => {
    renderTaskPanel({
      whiteboard: {
        unplacedCount: 0,
        hasNodes: false,
        open: false,
        applying: false,
      },
      onWhiteboardAction: vi.fn(),
    });
    expect(screen.queryByTestId("task-panel-whiteboard")).toBeNull();
  });

  it("shows Apply N to whiteboard, disables while applying, and converges to Open whiteboard", () => {
    const onAction = vi.fn();
    const { rerender } = renderTaskPanel({
      whiteboard: {
        unplacedCount: 3,
        hasNodes: false,
        open: false,
        applying: false,
      },
      onWhiteboardAction: onAction,
    });

    const btn = screen.getByTestId("task-panel-whiteboard-button");
    expect(btn).toHaveTextContent("Apply 3 to whiteboard");
    expect(btn).not.toBeDisabled();
    fireEvent.click(btn);
    expect(onAction).toHaveBeenCalledTimes(1);

    const labels = labelsCore();
    // Applying state
    rerender(
      <CommaI18nProvider locale="en">
        <TaskDetailsPanel
          conversation={conversation}
          groupId="grp_panel"
          open
          whiteboard={{
            unplacedCount: 3,
            hasNodes: false,
            open: true,
            applying: true,
          }}
          onWhiteboardAction={onAction}
        />
      </CommaI18nProvider>
    );
    const busyBtn = screen.getByTestId("task-panel-whiteboard-button");
    expect(busyBtn).toBeDisabled();
    expect(busyBtn).toHaveAttribute("aria-busy", "true");
    expect(busyBtn).toHaveTextContent("Applying to whiteboard…");

    // Converged to Open whiteboard
    rerender(
      <CommaI18nProvider locale="en">
        <TaskDetailsPanel
          conversation={conversation}
          groupId="grp_panel"
          open
          whiteboard={{
            unplacedCount: 0,
            hasNodes: true,
            open: true,
            applying: false,
          }}
          onWhiteboardAction={onAction}
        />
      </CommaI18nProvider>
    );
    const openBtn = screen.getByTestId("task-panel-whiteboard-button");
    expect(openBtn).not.toBeDisabled();
    expect(openBtn).toHaveAttribute("aria-pressed", "true");
    expect(openBtn).toHaveTextContent("Open Whiteboard");
    void labels;
  });

  it("hides Apply in read-only mode and only shows Open whiteboard when boardHasNodes", () => {
    const onAction = vi.fn();
    const { rerender } = renderTaskPanel({
      whiteboard: {
        unplacedCount: 2,
        hasNodes: false,
        open: false,
        applying: false,
        readOnly: true,
      },
      onWhiteboardAction: onAction,
    });
    expect(screen.queryByTestId("task-panel-whiteboard")).toBeNull();

    rerender(
      <CommaI18nProvider locale="en">
        <TaskDetailsPanel
          conversation={conversation}
          groupId="grp_panel"
          open
          whiteboard={{
            unplacedCount: 2,
            hasNodes: true,
            open: false,
            applying: false,
            readOnly: true,
          }}
          onWhiteboardAction={onAction}
        />
      </CommaI18nProvider>
    );
    const btn = screen.getByTestId("task-panel-whiteboard-button");
    expect(btn).toHaveTextContent("Open Whiteboard");
  });
});

function MediaMenuHarness({
  onAdd,
  canAdd,
}: {
  onAdd: (source: MediaMenuSource) => void;
  canAdd?: (source: MediaMenuSource) => boolean;
}) {
  const { open, menu } = useMediaContextMenu(vi.fn(), vi.fn(), onAdd, canAdd);
  const imgSource: MediaMenuSource = {
    fileName: "pic.png",
    kind: "image",
    fromAgent: true,
    blobUuid: "blob-img-1",
    attachment: {
      groupId: "g1",
      conversationId: "c1",
      messageId: "m_img",
      attachmentIndex: 0,
      fileName: "pic.png",
    },
    resolve: async () => new Blob(["img"], { type: "image/png" }),
  };
  const videoSource: MediaMenuSource = {
    fileName: "clip.mp4",
    kind: "video",
    fromAgent: true,
    blobUuid: "blob-vid-1",
    attachment: {
      groupId: "g1",
      conversationId: "c1",
      messageId: "m_vid",
      attachmentIndex: 1,
      fileName: "clip.mp4",
    },
    resolve: async () => new Blob(["vid"], { type: "video/mp4" }),
  };
  const orphanImage: MediaMenuSource = {
    fileName: "orphan.png",
    kind: "image",
    fromAgent: true,
    attachment: {
      groupId: "g1",
      conversationId: "c1",
      messageId: "m_orphan",
      attachmentIndex: 0,
      fileName: "orphan.png",
    },
    resolve: async () => new Blob(["img"], { type: "image/png" }),
  };
  return (
    <>
      <button type="button" onContextMenu={(e) => open(e, imgSource)}>
        <img alt="pic.png" src="data:image/png;base64,AA==" />
      </button>
      <video
        aria-label="clip.mp4"
        onContextMenu={(e) => open(e, { ...videoSource, video: e.currentTarget })}
      >
        <track kind="captions" />
      </video>
      <button type="button" onContextMenu={(e) => open(e, orphanImage)}>
        <img alt="orphan.png" src="data:image/png;base64,BB==" />
      </button>
      {menu}
    </>
  );
}

describe("useMediaContextMenu image + video Open in Whiteboard", () => {
  it("shows Open in Whiteboard on both image and video menus and respects dynamic canAddToWhiteboard", async () => {
    const onAdd = vi.fn();
    render(
      <CommaI18nProvider locale="en">
        <MediaMenuHarness
          onAdd={onAdd}
          canAdd={(src) => src.attachment?.messageId !== "m_orphan"}
        />
      </CommaI18nProvider>
    );

    // Video right-click menu includes Open in Whiteboard
    fireEvent.contextMenu(screen.getByLabelText("clip.mp4"), {
      clientX: 100,
      clientY: 100,
    });
    const vidMenu = await screen.findByRole("menu", { name: "Video actions" });
    const vidWbItem = within(vidMenu).getByRole("menuitem", {
      name: "Open in Whiteboard",
    });
    fireEvent.click(vidWbItem);
    await waitFor(() => expect(onAdd).toHaveBeenCalledTimes(1));
    expect(onAdd.mock.calls[0]?.[0]).toMatchObject({
      fileName: "clip.mp4",
      kind: "video",
      blobUuid: "blob-vid-1",
    });

    // Orphan Router Chat image hides Open in Whiteboard
    fireEvent.contextMenu(screen.getByRole("img", { name: "orphan.png" }), {
      clientX: 120,
      clientY: 120,
    });
    const orphanMenu = await screen.findByRole("menu", {
      name: "Image actions",
    });
    expect(
      within(orphanMenu).queryByRole("menuitem", { name: "Open in Whiteboard" })
    ).toBeNull();
  });
});

describe("WhiteboardPanel Wave 2: atomic batch dedup, canvas context menu, and layer shortcuts", () => {
  it("deduplicates cold-start batch against server live nodes by source_blob_uuid and commits once", async () => {
    const board = createEmptyBoard({
      id: "wb_w2",
      title: "Batch Board",
      conversationId: "cnv_w2",
      nowMs: BASE_TS,
    });
    board.nodes.push(
      makeNode({
        id: "existing_1",
        x: 0,
        y: 0,
        w: 200,
        h: 200,
        asset: {
          file_path: `/uploads/${"a".repeat(22)}-existing.png`,
          mime_type: "image/png",
          source_conversation_id: "cnv_router",
          source_message_id: "msg_router",
          source_attachment_index: 0,
          source_blob_uuid: "blob-already-on-board",
        },
      })
    );
    const { client, putCalls } = makeFakeClient(board);

    // Enqueue batch BEFORE WhiteboardPanel mounts (cold start!)
    enqueueIncomingWhiteboardBatch({
      groupId: "grp_w2",
      conversationId: "cnv_w2",
      boardId: "wb_w2",
      items: [
        {
          id: "dup-by-blob",
          kind: "image",
          groupId: "grp_w2",
          conversationId: "cnv_w2",
          boardId: "wb_w2",
          title: "Duplicate",
          asset: {
            file_path: `/uploads/${"b".repeat(22)}-dup.png`,
            mime_type: "image/png",
            source_conversation_id: "cnv_w2",
            source_message_id: "msg_task_1",
            source_attachment_index: 0,
            source_blob_uuid: "blob-already-on-board",
          },
          naturalWidth: 1024,
          naturalHeight: 1024,
        },
        {
          id: "fresh-1",
          kind: "image",
          groupId: "grp_w2",
          conversationId: "cnv_w2",
          boardId: "wb_w2",
          title: "Fresh 1",
          asset: {
            file_path: `/uploads/${"c".repeat(22)}-fresh1.png`,
            mime_type: "image/png",
            source_conversation_id: "cnv_w2",
            source_message_id: "msg_task_2",
            source_attachment_index: 0,
            source_blob_uuid: "blob-fresh-1",
          },
          naturalWidth: 1920,
          naturalHeight: 1080,
        },
        {
          id: "fresh-2",
          kind: "image",
          groupId: "grp_w2",
          conversationId: "cnv_w2",
          boardId: "wb_w2",
          title: "Fresh 2",
          asset: {
            file_path: `/uploads/${"d".repeat(22)}-fresh2.png`,
            mime_type: "image/png",
            source_conversation_id: "cnv_w2",
            source_message_id: "msg_task_2",
            source_attachment_index: 1,
            source_blob_uuid: "blob-fresh-2",
          },
          naturalWidth: 1080,
          naturalHeight: 1920,
        },
      ],
    });

    render(
      <CommaI18nProvider locale="en">
        <WhiteboardPanel
          workspaceId="ws_1"
          groupId="grp_w2"
          conversationId="cnv_w2"
          boardId="wb_w2"
          whiteboardClient={client}
        />
      </CommaI18nProvider>
    );

    await waitFor(() => expect(putCalls.length).toBeGreaterThanOrEqual(1));
    // Exactly 1 PUT commit with 3 total nodes (1 existing + 2 fresh, duplicate skipped!)
    expect(putCalls).toHaveLength(1);
    const saved = putCalls[0]!;
    expect(saved.nodes).toHaveLength(3);
    expect(saved.nodes.map((n) => n.title)).toEqual([
      "existing_1",
      "Fresh 1",
      "Fresh 2",
    ]);
    // Existing node untouched at (0, 0)
    expect(saved.nodes[0]).toMatchObject({ x: 0, y: 0 });
    // Fresh batch placed to the right at maxX + 64 = 264, minY = 0
    expect(saved.nodes[1]).toMatchObject({ x: 264, y: 0 });
    // Loaded store index reflects all 3 nodes and cross-surface blob UUIDs
    expect(getLoadedWhiteboardIndex("grp_w2", "wb_w2")?.nodeCount).toBe(3);
    expect(
      isMediaSourceOnLoadedWhiteboard("grp_w2", "wb_w2", "any_msg", 99, "blob-fresh-1")
    ).toBe(true);
  });

  it("opens Figma card context menu on right-click, selects unselected card, disables boundary layer items, and restricts read-only mode", async () => {
    const board = createEmptyBoard({
      id: "wb_ctx",
      title: "Ctx Board",
      conversationId: "cnv_ctx",
      nowMs: BASE_TS,
    });
    board.nodes.push(
      makeNode({ id: "bottom", x: 50, y: 50, w: 200, h: 160, z_index: 0 }),
      makeNode({ id: "top", x: 300, y: 50, w: 200, h: 160, z_index: 1 })
    );
    const { client, putCalls } = makeFakeClient(board);

    const { rerender } = render(
      <CommaI18nProvider locale="en">
        <WhiteboardPanel
          workspaceId="ws_1"
          groupId="grp_w2"
          conversationId="cnv_ctx"
          boardId="wb_ctx"
          whiteboardClient={client}
        />
      </CommaI18nProvider>
    );

    const canvas = await screen.findByTestId("whiteboard-canvas");
    vi.spyOn(canvas, "getBoundingClientRect").mockReturnValue({
      left: 0,
      top: 0,
      width: 800,
      height: 600,
      right: 800,
      bottom: 600,
      x: 0,
      y: 0,
      toJSON: () => ({}),
    });

    await waitFor(() =>
      expect(getLoadedWhiteboardIndex("grp_w2", "wb_ctx")?.nodeCount).toBe(2)
    );

    // Right-click unselected "bottom" card at (100, 100)
    fireEvent.contextMenu(canvas, { clientX: 100, clientY: 100 });
    const menu = await screen.findByTestId("whiteboard-card-context-menu");
    const bringFront = within(menu).getByRole("menuitem", {
      name: /Bring to front/,
    });
    const sendBack = within(menu).getByRole("menuitem", {
      name: /Send to back/,
    });
    expect(bringFront).not.toHaveAttribute("aria-disabled", "true");
    expect(sendBack).toHaveAttribute("aria-disabled", "true");

    // Click Bring to front -> bottom moves above top
    fireEvent.click(bringFront);
    await waitFor(() => expect(putCalls.length).toBeGreaterThanOrEqual(1));
    const latest = putCalls[putCalls.length - 1]!;
    const bottomAfter = latest.nodes.find((n) => n.id === "bottom")!;
    const topAfter = latest.nodes.find((n) => n.id === "top")!;
    expect(bottomAfter.z_index).toBeGreaterThan(topAfter.z_index);

    // Select all (multi-selection) via Cmd+A, then right-click one of the selected cards -> keeps multi-selection
    act(() => {
      fireEvent.keyDown(window, { key: "a", metaKey: true });
    });
    fireEvent.contextMenu(canvas, { clientX: 100, clientY: 100 });
    const multiMenu = await screen.findByTestId("whiteboard-card-context-menu");
    // Multi-selection menu omits single-image-only items like Crop / Quick edit
    expect(within(multiMenu).queryByRole("menuitem", { name: "Crop" })).toBeNull();
    expect(
      within(multiMenu).getByRole("menuitem", { name: "Duplicate" })
    ).toBeInTheDocument();
    fireEvent.keyDown(multiMenu, { key: "Escape" });

    // Read-only mode: only safe read-only items (Copy, Download), zero write/layer/delete items
    rerender(
      <CommaI18nProvider locale="en">
        <WhiteboardPanel
          workspaceId="ws_1"
          groupId="grp_w2"
          conversationId="cnv_ctx"
          boardId="wb_ctx"
          whiteboardClient={client}
          readOnly
        />
      </CommaI18nProvider>
    );
    fireEvent.contextMenu(canvas, { clientX: 100, clientY: 100 });
    const roMenu = await screen.findByTestId("whiteboard-card-context-menu");
    expect(
      within(roMenu)
        .getAllByRole("menuitem")
        .map((el) => el.textContent)
    ).toEqual(["Copy", "Download"]);
  });

  it("handles ], [, Cmd+], Cmd+[ keyboard shortcuts and ignores them when an input is focused", async () => {
    const board = createEmptyBoard({
      id: "wb_kbd",
      title: "Kbd Board",
      conversationId: "cnv_kbd",
      nowMs: BASE_TS,
    });
    board.nodes.push(
      makeNode({ id: "n1", x: 40, y: 40, w: 180, h: 140, z_index: 0 }),
      makeNode({ id: "n2", x: 260, y: 40, w: 180, h: 140, z_index: 1 })
    );
    const { client, putCalls } = makeFakeClient(board);

    render(
      <CommaI18nProvider locale="en">
        <div>
          <input data-testid="external-input" />
          <WhiteboardPanel
            workspaceId="ws_1"
            groupId="grp_w2"
            conversationId="cnv_kbd"
            boardId="wb_kbd"
            whiteboardClient={client}
          />
        </div>
      </CommaI18nProvider>
    );

    const canvas = await screen.findByTestId("whiteboard-canvas");
    vi.spyOn(canvas, "getBoundingClientRect").mockReturnValue({
      left: 0,
      top: 0,
      width: 800,
      height: 600,
      right: 800,
      bottom: 600,
      x: 0,
      y: 0,
      toJSON: () => ({}),
    });

    await waitFor(() =>
      expect(getLoadedWhiteboardIndex("grp_w2", "wb_kbd")?.nodeCount).toBe(2)
    );

    // Select n1 via pointer down/up
    fireEvent.pointerDown(canvas, { button: 0, clientX: 100, clientY: 100 });
    fireEvent.pointerUp(canvas, { button: 0, clientX: 100, clientY: 100 });

    // Focus external input -> pressing `]` must NOT reorder
    const input = screen.getByTestId("external-input");
    input.focus();
    fireEvent.keyDown(input, { key: "]" });
    expect(putCalls).toHaveLength(0);

    // Return focus to whiteboard panel and press `]` -> brings n1 to front
    screen.getByTestId("whiteboard-panel").focus();
    act(() => {
      fireEvent.keyDown(window, { key: "]" });
    });
    await waitFor(() => expect(putCalls.length).toBeGreaterThanOrEqual(1));
    const afterFront = putCalls[putCalls.length - 1]!;
    expect(afterFront.nodes.find((n) => n.id === "n1")!.z_index).toBeGreaterThan(
      afterFront.nodes.find((n) => n.id === "n2")!.z_index
    );

    // Press `Cmd+[` -> sends n1 backward
    const prevCount = putCalls.length;
    act(() => {
      fireEvent.keyDown(window, { key: "[", metaKey: true });
    });
    await waitFor(() => expect(putCalls.length).toBeGreaterThan(prevCount));
    const afterBack = putCalls[putCalls.length - 1]!;
    expect(afterBack.nodes.find((n) => n.id === "n1")!.z_index).toBeLessThan(
      afterBack.nodes.find((n) => n.id === "n2")!.z_index
    );
  });
});
