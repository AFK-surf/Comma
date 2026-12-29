import {
  cleanup,
  fireEvent,
  render,
  screen,
  waitFor,
  within,
} from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";
import { CommaI18nProvider } from "@comma/i18n/react";
import { DraftSelectionsProvider } from "../../chat/composer/draftSelections";
import { CommaAuthContext, type CommaAuthContextValue } from "../../auth-context";
import {
  createEmptyBoard,
  FULL_CROP,
  type WhiteboardDocument,
  type WhiteboardNode,
} from "../engine/schema";
import type { WhiteboardClient } from "../whiteboardApi";
import { WhiteboardPanel } from "../WhiteboardPanel";

const mockChatRegistry = {
  retain: () => ({
    channel: {
      getSnapshot: () => ({ messages: [], status: "ready" }),
      subscribe: () => () => {},
    },
    release: () => {},
  }),
};

vi.mock("../../chat/ChatProvider", () => ({
  useChatRegistry: () => mockChatRegistry,
  useOptionalChatRegistry: () => mockChatRegistry,
}));

const BASE_TS = 1_798_218_202_000;

afterEach(() => {
  cleanup();
  localStorage.clear();
});

function createFakeAuth(): CommaAuthContextValue {
  const controller = new AbortController();
  return {
    apiBaseUrl: "https://api.example",
    authenticated: true,
    productLease: {} as CommaAuthContextValue["productLease"],
    sessionSignal: controller.signal,
    sessionTransport: {
      credentials: "include",
      signal: controller.signal,
      applyHeaders: () => {},
      reportSessionRejection: () => {},
    },
    signOut: () => {},
    userEmail: "lin@example.com",
  };
}

function makeImageNode(
  id: string,
  title: string,
  x: number,
  y: number,
  filePath: string
): WhiteboardNode {
  return {
    id,
    kind: "image",
    x,
    y,
    w: 200,
    h: 160,
    natural_w: 200,
    natural_h: 160,
    z_index: x > 200 ? 2 : 1,
    locked: false,
    title,
    asset: {
      file_path: filePath,
      mime_type: "image/png",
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
  };
}

function createMemoryWhiteboardClient(initialNodes: WhiteboardNode[]) {
  const savedDocs: WhiteboardDocument[] = [];
  const doc = createEmptyBoard({
    id: "wb_focus_test",
    title: "Focus Board",
    conversationId: "cnv_task_1",
    nowMs: BASE_TS,
  });
  doc.nodes = initialNodes;
  let currentDoc = doc;
  let rev = 1;

  const client: WhiteboardClient = {
    getWhiteboard: vi.fn(async () => ({
      kind: "ok" as const,
      board: structuredClone(currentDoc),
      revision: `"rev-${rev}"`,
    })),
    putWhiteboard: vi.fn(async (_groupId, board) => {
      rev += 1;
      currentDoc = structuredClone(board);
      savedDocs.push(structuredClone(board));
      return {
        kind: "ok" as const,
        board: structuredClone(board),
        revision: `"rev-${rev}"`,
      };
    }),
    pinMessageAttachment: vi.fn(async () => ({
      path: "/uploads/aaaaaaaaaaaaaaaaaaaaaa-pin.png",
      name: "pin.png",
      size: 16,
    })),
    uploadGroupFile: vi.fn(async () => ({
      path: "/uploads/aaaaaaaaaaaaaaaaaaaaaa-up.png",
      name: "up.png",
      size: 16,
    })),
    fetchGroupFileBlob: vi.fn(async () => null),
    runImageOp: vi.fn(async () => ({
      file_path: "/uploads/aaaaaaaaaaaaaaaaaaaaaa-out.png",
      mime_type: "image/png",
      name: "out.png",
      size: 16,
    })),
  };

  return { client, savedDocs };
}

function mockCanvasViewport(canvas: HTMLCanvasElement, w = 800, h = 600) {
  vi.spyOn(canvas, "getBoundingClientRect").mockReturnValue({
    left: 0,
    top: 0,
    right: w,
    bottom: h,
    width: w,
    height: h,
    x: 0,
    y: 0,
    toJSON: () => ({}),
  });
}

describe("WhiteboardPanel focus scoping and Quick Edit keyboard isolation", () => {
  it("does not hijack Backspace, Cmd+A, Space, or Arrow keys when clicking left Task Chat body (activeElement === document.body), and works again on canvas click", async () => {
    const node1 = makeImageNode(
      "n_img_1",
      "Poster 1",
      40,
      40,
      "/uploads/aaaaaaaaaaaaaaaaaaaaaa-p1.png"
    );
    const node2 = makeImageNode(
      "n_img_2",
      "Poster 2",
      320,
      40,
      "/uploads/bbbbbbbbbbbbbbbbbbbbbb-p2.png"
    );
    const { client, savedDocs } = createMemoryWhiteboardClient([node1, node2]);

    render(
      <CommaI18nProvider locale="en">
        <CommaAuthContext.Provider value={createFakeAuth()}>
          <DraftSelectionsProvider>
            <div data-testid="split-layout">
              <section data-testid="left-task-chat">
                <article data-testid="left-chat-message">
                  Select this message text in Task Chat
                </article>
                <textarea data-testid="left-chat-input" aria-label="Chat input" />
              </section>
              <div style={{ width: 800, height: 600 }}>
                <WhiteboardPanel
                  workspaceId="ws_1"
                  groupId="grp_1"
                  conversationId="cnv_task_1"
                  boardId="wb_focus_test"
                  isActive
                  whiteboardClient={client}
                />
              </div>
            </div>
          </DraftSelectionsProvider>
        </CommaAuthContext.Provider>
      </CommaI18nProvider>
    );

    const canvas = screen.getByTestId("whiteboard-canvas") as HTMLCanvasElement;
    mockCanvasViewport(canvas);

    await waitFor(() => expect(client.getWhiteboard).toHaveBeenCalledTimes(1));

    // Click node1 on the whiteboard canvas to select it
    fireEvent.pointerDown(canvas, { clientX: 140, clientY: 120, button: 0 });
    fireEvent.pointerUp(canvas, { clientX: 140, clientY: 120, button: 0 });

    // Single selection shows FloatingToolbar with Quick edit button
    await screen.findByTestId("whiteboard-action-quick-edit");
    const savesBeforeChatClick = savedDocs.length;

    // Simulate user clicking left Task Chat message body (focus falls back to document.body)
    const leftMsg = screen.getByTestId("left-chat-message");
    fireEvent.pointerDown(leftMsg);
    fireEvent.click(leftMsg);
    if (document.activeElement instanceof HTMLElement) {
      document.activeElement.blur();
    }
    expect(document.activeElement).toBe(document.body);

    // Backspace / Delete / Cmd+A / Space / ArrowRight must NOT affect the whiteboard
    fireEvent.keyDown(document.body, { key: "Backspace" });
    fireEvent.keyDown(document.body, { key: "Delete" });
    fireEvent.keyDown(document.body, { key: "a", metaKey: true });
    fireEvent.keyDown(document.body, { key: " ", code: "Space" });
    fireEvent.keyDown(document.body, { key: "ArrowRight" });

    // Single selection is preserved (Cmd+A did not selectAll -> Quick edit still present)
    expect(screen.getByTestId("whiteboard-action-quick-edit")).toBeTruthy();
    // Space did not turn canvas cursor into grab
    expect(canvas.style.cursor).not.toBe("grab");
    // Zero deletes and zero nudges saved
    expect(savedDocs.length).toBe(savesBeforeChatClick);

    // Focus left chat textarea and press Backspace -> still zero deletes
    const chatInput = screen.getByTestId("left-chat-input");
    chatInput.focus();
    fireEvent.keyDown(chatInput, { key: "Backspace" });
    expect(savedDocs.length).toBe(savesBeforeChatClick);

    // Click back on whiteboard canvas (node1) and press Backspace -> deletes node1
    fireEvent.pointerDown(canvas, { clientX: 140, clientY: 120, button: 0 });
    fireEvent.pointerUp(canvas, { clientX: 140, clientY: 120, button: 0 });
    fireEvent.keyDown(window, { key: "Backspace" });

    await waitFor(() => {
      const latest = savedDocs.at(-1);
      expect(latest?.nodes.map((n) => n.id)).toEqual(["n_img_2"]);
    });
  });

  it("isolates Quick Edit input & Apply button from canvas Backspace/Escape, ignores IME composing Escape, and restores panel focus on Escape", async () => {
    const node1 = makeImageNode(
      "n_img_1",
      "Poster 1",
      40,
      40,
      "/uploads/aaaaaaaaaaaaaaaaaaaaaa-p1.png"
    );
    const { client, savedDocs } = createMemoryWhiteboardClient([node1]);

    render(
      <CommaI18nProvider locale="en">
        <CommaAuthContext.Provider value={createFakeAuth()}>
          <DraftSelectionsProvider>
            <div style={{ width: 800, height: 600 }}>
              <WhiteboardPanel
                workspaceId="ws_1"
                groupId="grp_1"
                conversationId="cnv_task_1"
                boardId="wb_focus_test"
                isActive
                whiteboardClient={client}
              />
            </div>
          </DraftSelectionsProvider>
        </CommaAuthContext.Provider>
      </CommaI18nProvider>
    );

    const panel = screen.getByTestId("whiteboard-panel");
    const canvas = screen.getByTestId("whiteboard-canvas") as HTMLCanvasElement;
    mockCanvasViewport(canvas);

    await waitFor(() => expect(client.getWhiteboard).toHaveBeenCalledTimes(1));

    // Select node1 and open Quick Edit
    fireEvent.pointerDown(canvas, { clientX: 140, clientY: 120, button: 0 });
    fireEvent.pointerUp(canvas, { clientX: 140, clientY: 120, button: 0 });
    const quickEditBtn = await screen.findByTestId("whiteboard-action-quick-edit");
    fireEvent.click(quickEditBtn);

    const form = await screen.findByTestId("whiteboard-quick-edit-form");
    const input = form.querySelector("input") as HTMLInputElement;
    const applyBtn = form.querySelector('button[type="submit"]') as HTMLButtonElement;
    expect(input).toBeTruthy();
    expect(applyBtn).toBeTruthy();
    expect(document.activeElement).toBe(input);

    // Type a prompt so Apply button becomes enabled
    fireEvent.change(input, { target: { value: "make it brighter" } });
    expect(applyBtn.disabled).toBe(false);

    // IME composing Escape inside input must NOT close Quick Edit
    const composingEsc = new KeyboardEvent("keydown", {
      key: "Escape",
      isComposing: true,
      bubbles: true,
      cancelable: true,
    });
    input.dispatchEvent(composingEsc);
    expect(screen.getByTestId("whiteboard-quick-edit-form")).toBeTruthy();

    // Move focus to Apply button (simulating Tab)
    applyBtn.focus();
    expect(document.activeElement).toBe(applyBtn);

    const savesBefore = savedDocs.length;

    // Pressing Backspace / Delete / ArrowRight on Apply button must NOT delete or nudge the card
    fireEvent.keyDown(applyBtn, { key: "Backspace" });
    fireEvent.keyDown(applyBtn, { key: "Delete" });
    fireEvent.keyDown(applyBtn, { key: "ArrowRight" });
    expect(screen.getByTestId("whiteboard-quick-edit-form")).toBeTruthy();
    expect(screen.getByTestId("whiteboard-floating-toolbar")).toBeTruthy();
    expect(savedDocs.length).toBe(savesBefore);

    // Pressing non-composing Escape on Apply button closes Quick Edit ONLY,
    // keeps card selection intact, and returns focus to WhiteboardPanel
    fireEvent.keyDown(applyBtn, { key: "Escape" });
    await waitFor(() => {
      expect(screen.queryByTestId("whiteboard-quick-edit-form")).toBeNull();
    });
    expect(screen.getByTestId("whiteboard-floating-toolbar")).toBeTruthy();
    expect(panel.contains(document.activeElement)).toBe(true);

    // Now pressing Backspace works immediately without an extra canvas click
    fireEvent.keyDown(window, { key: "Backspace" });
    await waitFor(() => {
      const latest = savedDocs.at(-1);
      expect(latest?.nodes).toHaveLength(0);
    });
  });

  it("P1-R2-2: clicking left Task Chat text to close context menu does not steal focus back to whiteboard", async () => {
    const { client, savedDocs } = createMemoryWhiteboardClient([
      makeImageNode(
        "n1",
        "Card 1",
        60,
        60,
        "/uploads/aaaaaaaaaaaaaaaaaaaaaa-card1.png"
      ),
    ]);

    render(
      <CommaI18nProvider>
        <CommaAuthContext.Provider value={createFakeAuth()}>
          <DraftSelectionsProvider>
            <div style={{ display: "flex", width: 1200, height: 800 }}>
              <article data-testid="task-chat-body">
                <p>Task Chat transcript text</p>
              </article>
              <div style={{ width: 800, height: 600 }}>
                <WhiteboardPanel
                  workspaceId="ws_1"
                  groupId="grp_1"
                  conversationId="cnv_task_r2_1"
                  boardId="wb_r2_1"
                  isActive
                  whiteboardClient={client}
                />
              </div>
            </div>
          </DraftSelectionsProvider>
        </CommaAuthContext.Provider>
      </CommaI18nProvider>
    );

    const canvas = screen.getByTestId("whiteboard-canvas") as HTMLCanvasElement;
    mockCanvasViewport(canvas);
    await waitFor(() => expect(client.getWhiteboard).toHaveBeenCalledTimes(1));

    // Click card to select and focus whiteboard
    fireEvent.pointerDown(canvas, {
      clientX: 120,
      clientY: 120,
      button: 0,
      pointerId: 1,
    });
    fireEvent.pointerUp(canvas, {
      clientX: 120,
      clientY: 120,
      button: 0,
      pointerId: 1,
    });
    await screen.findByTestId("whiteboard-action-quick-edit");
    const panel = screen.getByTestId("whiteboard-panel");
    expect(panel.contains(document.activeElement)).toBe(true);

    // Right-click card to open portal context menu
    fireEvent.contextMenu(canvas, { clientX: 120, clientY: 120 });
    const menu = await screen.findByTestId("whiteboard-card-context-menu");
    expect(menu.closest("[data-whiteboard-portal]")).not.toBeNull();

    // Click non-focusable Task Chat <article> outside the whiteboard to dismiss the menu
    const taskChatBody = screen.getByTestId("task-chat-body");
    fireEvent.pointerDown(taskChatBody);
    fireEvent.mouseDown(taskChatBody);
    fireEvent.pointerUp(taskChatBody);
    fireEvent.mouseUp(taskChatBody);
    fireEvent.click(taskChatBody);

    await waitFor(() => {
      expect(screen.queryByTestId("whiteboard-card-context-menu")).toBeNull();
    });
    await Promise.resolve();
    expect(panel.contains(document.activeElement)).toBe(false);

    // Backspace / Cmd+A / Space must NOT be hijacked by the whiteboard
    const savesBefore = savedDocs.length;
    fireEvent.keyDown(window, { key: "Backspace" });
    fireEvent.keyDown(window, { key: "a", metaKey: true });
    const spaceEvent = new KeyboardEvent("keydown", {
      key: " ",
      code: "Space",
      bubbles: true,
      cancelable: true,
    });
    window.dispatchEvent(spaceEvent);
    expect(spaceEvent.defaultPrevented).toBe(false);
    expect(savedDocs.length).toBe(savesBefore);
  });

  it("P1-R2-2: closing context menu via Escape or menu action immediately restores panel focus, and Quick edit focuses its input", async () => {
    const { client, savedDocs } = createMemoryWhiteboardClient([
      makeImageNode(
        "n1",
        "Card 1",
        60,
        60,
        "/uploads/aaaaaaaaaaaaaaaaaaaaaa-card1.png"
      ),
    ]);

    render(
      <CommaI18nProvider>
        <CommaAuthContext.Provider value={createFakeAuth()}>
          <DraftSelectionsProvider>
            <div style={{ width: 800, height: 600 }}>
              <WhiteboardPanel
                workspaceId="ws_1"
                groupId="grp_1"
                conversationId="cnv_task_r2_2"
                boardId="wb_r2_2"
                isActive
                whiteboardClient={client}
              />
            </div>
          </DraftSelectionsProvider>
        </CommaAuthContext.Provider>
      </CommaI18nProvider>
    );

    const canvas = screen.getByTestId("whiteboard-canvas") as HTMLCanvasElement;
    mockCanvasViewport(canvas);
    await waitFor(() => expect(client.getWhiteboard).toHaveBeenCalledTimes(1));

    // Select card & focus panel
    fireEvent.pointerDown(canvas, {
      clientX: 120,
      clientY: 120,
      button: 0,
      pointerId: 1,
    });
    fireEvent.pointerUp(canvas, {
      clientX: 120,
      clientY: 120,
      button: 0,
      pointerId: 1,
    });
    await screen.findByTestId("whiteboard-action-quick-edit");
    const panel = screen.getByTestId("whiteboard-panel");

    // 1. Open context menu and trigger Duplicate -> panel immediately regains focus so Cmd+Z works
    fireEvent.contextMenu(canvas, { clientX: 120, clientY: 120 });
    const menu = await screen.findByTestId("whiteboard-card-context-menu");
    const duplicateItem = within(menu).getByText("Duplicate");
    fireEvent.pointerDown(duplicateItem);
    fireEvent.click(duplicateItem);

    await waitFor(() => {
      expect(screen.queryByTestId("whiteboard-card-context-menu")).toBeNull();
      expect(savedDocs.at(-1)?.nodes.length).toBe(2);
    });
    await waitFor(() => {
      expect(panel.contains(document.activeElement)).toBe(true);
    });

    // Cmd+Z immediately undoes the duplicate without needing to click canvas again
    fireEvent.keyDown(window, { key: "z", metaKey: true });
    await waitFor(() => {
      expect(savedDocs.at(-1)?.nodes.length).toBe(1);
    });

    // 2. Open context menu and trigger Quick edit -> Quick Edit input gets focus (not stolen back by panel)
    fireEvent.contextMenu(canvas, { clientX: 120, clientY: 120 });
    const menuForQuickEdit = await screen.findByTestId("whiteboard-card-context-menu");
    const quickEditItem = within(menuForQuickEdit).getByText("Quick edit");
    fireEvent.pointerDown(quickEditItem);
    fireEvent.click(quickEditItem);

    const quickEditForm = await screen.findByTestId("whiteboard-quick-edit-form");
    const quickEditInput = within(quickEditForm).getByRole("textbox");
    await waitFor(() => {
      expect(document.activeElement).toBe(quickEditInput);
    });
    // Backspace inside Quick Edit input must NOT delete the card
    const savesBeforeBs = savedDocs.length;
    fireEvent.keyDown(quickEditInput, { key: "Backspace" });
    expect(savedDocs.length).toBe(savesBeforeBs);

    // Close Quick Edit with Escape -> panel regains focus
    fireEvent.keyDown(quickEditInput, { key: "Escape" });
    await waitFor(() => {
      expect(screen.queryByTestId("whiteboard-quick-edit-form")).toBeNull();
      expect(panel.contains(document.activeElement)).toBe(true);
    });

    // 3. Open context menu and close with Escape -> panel regains focus so Backspace deletes the card
    fireEvent.contextMenu(canvas, { clientX: 120, clientY: 120 });
    const menuAgain = await screen.findByTestId("whiteboard-card-context-menu");
    fireEvent.keyDown(menuAgain, { key: "Escape" });
    await waitFor(() => {
      expect(screen.queryByTestId("whiteboard-card-context-menu")).toBeNull();
      expect(panel.contains(document.activeElement)).toBe(true);
    });

    fireEvent.keyDown(window, { key: "Backspace" });
    await waitFor(() => {
      expect(savedDocs.at(-1)?.nodes.length).toBe(0);
    });
  });

  it("P1-R2-3: Space after pointer-clicking a button enters grab pan without re-triggering button, ignores modified Space, and yields to keyboard-focused button", async () => {
    const { client } = createMemoryWhiteboardClient([
      makeImageNode(
        "n1",
        "Card 1",
        60,
        60,
        "/uploads/aaaaaaaaaaaaaaaaaaaaaa-card1.png"
      ),
    ]);

    render(
      <CommaI18nProvider>
        <CommaAuthContext.Provider value={createFakeAuth()}>
          <DraftSelectionsProvider>
            <div style={{ width: 800, height: 600 }}>
              <WhiteboardPanel
                workspaceId="ws_1"
                groupId="grp_1"
                conversationId="cnv_task_r2_3"
                boardId="wb_r2_3"
                isActive
                whiteboardClient={client}
              />
            </div>
          </DraftSelectionsProvider>
        </CommaAuthContext.Provider>
      </CommaI18nProvider>
    );

    const canvas = screen.getByTestId("whiteboard-canvas") as HTMLCanvasElement;
    mockCanvasViewport(canvas);
    await waitFor(() => expect(client.getWhiteboard).toHaveBeenCalledTimes(1));

    // Pointer-click the grid toggle button in the dock so it receives pointer focus (no data-focus-visible)
    const gridBtn = screen.getByTestId("whiteboard-grid-toggle");
    fireEvent.pointerDown(gridBtn);
    fireEvent.mouseDown(gridBtn);
    gridBtn.focus();
    fireEvent.pointerUp(gridBtn);
    fireEvent.mouseUp(gridBtn);
    fireEvent.click(gridBtn);
    expect(document.activeElement).toBe(gridBtn);
    expect(gridBtn.hasAttribute("data-focus-visible")).toBe(false);
    const pressedAfterClick = gridBtn.getAttribute("aria-pressed");

    // 1. Ctrl+Space / Cmd+Space / Alt+Space must NOT trigger grab pan or be prevented by panel
    const panel = screen.getByTestId("whiteboard-panel");
    panel.focus();
    for (const mods of [{ ctrlKey: true }, { metaKey: true }, { altKey: true }]) {
      const modSpace = new KeyboardEvent("keydown", {
        key: " ",
        code: "Space",
        bubbles: true,
        cancelable: true,
        ...mods,
      });
      panel.dispatchEvent(modSpace);
      expect(modSpace.defaultPrevented).toBe(false);
      expect(canvas.style.cursor).not.toBe("grab");
    }
    // Re-focus gridBtn via pointer
    fireEvent.pointerDown(gridBtn);
    fireEvent.mouseDown(gridBtn);
    gridBtn.focus();
    fireEvent.pointerUp(gridBtn);
    fireEvent.mouseUp(gridBtn);
    expect(document.activeElement).toBe(gridBtn);
    expect(gridBtn.hasAttribute("data-focus-visible")).toBe(false);

    // 2. Plain Space while button is pointer-focused enters grab pan and prevents button activation
    const spaceEvent = new KeyboardEvent("keydown", {
      key: " ",
      code: "Space",
      bubbles: true,
      cancelable: true,
    });
    gridBtn.dispatchEvent(spaceEvent);
    expect(spaceEvent.defaultPrevented).toBe(true);
    expect(canvas.style.cursor).toBe("grab");
    expect(gridBtn.getAttribute("aria-pressed")).toBe(pressedAfterClick);

    // Release Space -> cursor leaves grab
    fireEvent.keyUp(window, { key: " ", code: "Space" });
    expect(canvas.style.cursor).not.toBe("grab");

    // 3. When button is keyboard-focused (data-focus-visible), Space yields to the button
    fireEvent.keyDown(document.body, { key: "Tab" });
    gridBtn.blur();
    gridBtn.focus();
    gridBtn.setAttribute("data-focus-visible", "true");
    const kbSpace = new KeyboardEvent("keydown", {
      key: " ",
      code: "Space",
      bubbles: true,
      cancelable: true,
    });
    gridBtn.dispatchEvent(kbSpace);
    expect(canvas.style.cursor).not.toBe("grab");
  });
});
