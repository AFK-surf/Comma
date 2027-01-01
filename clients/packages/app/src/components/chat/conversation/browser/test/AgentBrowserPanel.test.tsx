import { render, screen, waitFor, fireEvent, act } from "@comma/test-utils/render";
import userEvent from "@testing-library/user-event";
import { it, expect, vi } from "vitest";
import { renderHook, within } from "@testing-library/react";
import { uiClock } from "@comma/ui/clock";
import { AgentBrowserPanel } from "../AgentBrowserPanel";
import { BrowserScreen } from "../BrowserScreen";
import { placeWindow } from "../FloatingAgentBrowser";
import { useBrowserStream } from "../useBrowserStream";
import { useSessionBrowser } from "../useSessionBrowser";
import { ConversationView } from "../../ConversationView";
import { fixedDraftSource } from "../../../composer/conversationDraft";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import type { ReactNode } from "react";
import type { BrowserViewInput } from "@comma/core/contract";

const frame = (seq: number) => ({ seq, data: "", width: 1280, height: 720 });

const text = () =>
  screen.queryByRole("textbox", { name: "Text to type in the browser" });

type MockCanvasImage = {
  src: string;
  naturalWidth: number;
  naturalHeight: number;
  listeners: Record<string, Array<() => void>>;
  addEventListener: (type: string, cb: () => void) => void;
  emit: (type: "load" | "error") => void;
};

function installMockImageAndCanvas() {
  const images: MockCanvasImage[] = [];
  class MockImage {
    src = "";
    naturalWidth = 1280;
    naturalHeight = 720;
    listeners: Record<string, Array<() => void>> = {};
    constructor() {
      images.push(this);
    }
    addEventListener(type: string, cb: () => void) {
      (this.listeners[type] ??= []).push(cb);
    }
    emit(type: "load" | "error") {
      for (const cb of this.listeners[type] ?? []) cb();
    }
  }
  vi.stubGlobal("Image", MockImage);
  const drawImage = vi.fn();
  const clearRect = vi.fn();
  const getContextSpy = vi
    .spyOn(HTMLCanvasElement.prototype, "getContext")
    .mockReturnValue({
      drawImage,
      clearRect,
    } as unknown as CanvasRenderingContext2D);
  return {
    images,
    drawImage,
    clearRect,
    restore: () => {
      getContextSpy.mockRestore();
      vi.unstubAllGlobals();
    },
  };
}

it("offers text input only under takeover after first frame presents and clears draft across tab switches", async () => {
  const mock = installMockImageAndCanvas();
  try {
    const binding = {
      agent_id: "agent",
      session_id: "session",
      status: "ready",
      control: "agent" as const,
      busy: false,
      updated_at: "2026-09-28T00:00:00.000000Z",
    };
    // What the core streams of the browser; the test moves it on as the core would.
    let view: Record<string, unknown> = {
      tabs: [
        { tab_id: "tab", title: "Test page", url: "https://example.com" },
        { tab_id: "tab-b", title: "Tab B", url: "https://two.example.com" },
      ],
      tab: "tab",
      status: "agent",
      controlling: false,
      error: null,
      pending: false,
      frame: null,
    };
    const unsubscribed: Record<string, unknown>[] = [];
    const core = createScriptedCore({
      values: (topic) => (topic.topic === "browserView" ? view : undefined),
      calls: (name) =>
        name === "browserView.command"
          ? { closed: false }
          : name === "browserView.input"
            ? true
            : null,
      onUnsubscribe: (topic) => unsubscribed.push(topic),
    });
    const { unmount } = render(
      core.wrap(
        <AgentBrowserPanel
          workspaceId="workspace"
          id="browser-panel"
          binding={binding}
          onRefresh={() => {}}
        />
      )
    );
    await screen.findByDisplayValue("example.com");
    expect(text()).toBeNull();
    await userEvent.click(screen.getByRole("button", { name: "Take control" }));
    const [taken] = core.sentTo("browserView.command") as Record<string, unknown>[];
    expect(taken).toMatchObject({
      workspace: "workspace",
      agent: "agent",
      session: "session",
      operation: "take_control",
    });
    // Controlling before first frame presents must still gate the text input bar.
    act(() => {
      view = { ...view, controlling: true, status: "human" };
      core.changed("browserView");
    });
    expect(text()).toBeNull();

    // Once first frame arrives and finishes decoding, text input bar becomes available.
    act(() => {
      view = { ...view, frame: frame(1) };
      core.changed("browserView");
    });
    await waitFor(() => expect(mock.images.length).toBeGreaterThan(0));
    act(() => {
      mock.images.at(-1)?.emit("load");
    });
    await waitFor(() => expect(text()).toBeEnabled());
    fireEvent.change(text()!, { target: { value: "中文輸入" } });
    await userEvent.click(screen.getByRole("button", { name: "Send text" }));
    await waitFor(() =>
      expect(core.sentTo("browserView.input")).toEqual([
        expect.objectContaining({
          viewer: taken!.viewer,
          tab: "tab",
          input: { type: "text", text: "中文輸入" },
        }),
      ])
    );

    // Draft filled on tab A, then switch to tab B with frame: null & controlling: true -> text bar hidden, zero extra POSTs.
    fireEvent.change(text()!, { target: { value: "draft-on-A" } });
    act(() => {
      view = { ...view, tab: "tab-b", frame: null, controlling: true };
      core.changed("browserView");
    });
    await waitFor(() => expect(text()).toBeNull());
    // No draft-on-A text sent and zero inputs sent to tab-b (only the 4 modifier releases flushed to old tab).
    expect(
      (
        core.sentTo("browserView.input") as Array<{
          tab?: string;
          input?: { type: string };
        }>
      ).filter((entry) => entry.input?.type === "text" || entry.tab === "tab-b")
    ).toHaveLength(1);

    await userEvent.click(screen.getByRole("button", { name: "Return to agent" }));
    expect(core.sentTo("browserView.command").at(-1)).toMatchObject({
      operation: "return_control",
    });
    act(() => {
      view = {
        ...view,
        controlling: false,
        status: "agent",
        storageError: "browser_storage_partially_saved",
      };
      core.changed("browserView");
    });
    await waitFor(() => expect(text()).toBeNull());
    expect(screen.getByRole("alert")).toHaveTextContent(
      "Some browser changes were saved."
    );
    unmount();
    // The panel lets go of the stream at once.
    await waitFor(() =>
      expect(unsubscribed).toContainEqual(
        expect.objectContaining({ topic: "browserView" })
      )
    );
  } finally {
    mock.restore();
  }
});

it("says why the browser cannot be shown and reconnects from there", async () => {
  const binding = {
    agent_id: "agent",
    session_id: "session",
    status: "ready",
    control: "agent" as const,
    busy: false,
    updated_at: "2026-09-28T00:00:00.000000Z",
  };
  // The core could not read the tabs: the agent's last browser action is still running.
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "browserView"
        ? {
            tabs: [],
            tab: "",
            status: "disconnected",
            controlling: false,
            error: "busy",
            pending: false,
            frame: null,
          }
        : undefined,
    calls: (name) => (name === "browserView.command" ? { closed: false } : null),
  });
  let refreshed = 0;
  render(
    core.wrap(
      <AgentBrowserPanel
        workspaceId="workspace"
        id="browser-panel"
        binding={binding}
        onRefresh={() => refreshed++}
      />
    )
  );
  await screen.findByText(
    "The agent's last browser action hasn't finished. Reconnect in a moment; if it stays stuck, close the browser and ask the agent to open it again."
  );
  expect(screen.queryByRole("status", { name: "Loading browser…" })).toBeNull();
  await userEvent.click(screen.getByRole("button", { name: "Reconnect" }));
  expect(core.sentTo("browserView.reconnect")).toEqual([
    expect.objectContaining({ agent: "agent", session: "session" }),
  ]);
  expect(refreshed).toBe(1);
  // A browser left busy by an action whose outcome is unknown stays so until it is closed;
  // closing stops whatever the agent still runs, so the reader confirms it first.
  await userEvent.click(screen.getByRole("button", { name: "Close browser" }));
  const confirm = await screen.findByRole("dialog");
  expect(confirm).toHaveTextContent(
    "stops the browser action the agent may still be running"
  );
  await userEvent.click(within(confirm).getByRole("button", { name: "Cancel" }));
  await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull());
  expect(core.sentTo("browserView.command")).toEqual([]);
  await userEvent.click(screen.getByRole("button", { name: "Close browser" }));
  const closing = await screen.findByRole("dialog");
  await userEvent.click(within(closing).getByRole("button", { name: "Close browser" }));
  expect(core.sentTo("browserView.command")).toEqual([
    expect.objectContaining({ agent: "agent", session: "session", operation: "close" }),
  ]);
});

it("shows the browser again once the agent's action ends and the reader reconnects", async () => {
  const binding = {
    agent_id: "agent",
    session_id: "session",
    status: "ready",
    control: "agent" as const,
    busy: false,
    updated_at: "2026-09-28T00:00:00.000000Z",
  };
  let view: Record<string, unknown> = {
    tabs: [],
    tab: "",
    status: "disconnected",
    controlling: false,
    error: "busy",
    pending: false,
    frame: null,
  };
  const core = createScriptedCore({
    values: (topic) => (topic.topic === "browserView" ? view : undefined),
  });
  render(
    core.wrap(
      <AgentBrowserPanel
        workspaceId="workspace"
        id="browser-panel"
        binding={binding}
        onRefresh={() => {}}
      />
    )
  );
  await userEvent.click(await screen.findByRole("button", { name: "Reconnect" }));
  // The agent's action has ended: the core reads the tabs and streams the first one.
  act(() => {
    view = {
      tabs: [{ tab_id: "tab", title: "Test page", url: "https://example.com" }],
      tab: "tab",
      status: "agent",
      controlling: false,
      error: null,
      pending: false,
      frame: frame(1),
    };
    core.changed("browserView");
  });
  await screen.findByDisplayValue("example.com");
  expect(screen.queryByRole("button", { name: "Reconnect" })).toBeNull();
  expect(screen.queryByRole("button", { name: "Close browser" })).toBeNull();
  expect(core.sentTo("browserView.command")).toEqual([]);
});

it("keeps a live screen when the browser refuses a takeover as busy", async () => {
  const mock = installMockImageAndCanvas();
  try {
    const binding = {
      agent_id: "agent",
      session_id: "session",
      status: "ready",
      control: "agent" as const,
      busy: false,
      updated_at: "2026-09-28T00:00:00.000000Z",
    };
    let view: Record<string, unknown> = {
      tabs: [{ tab_id: "tab", title: "Test page", url: "https://example.com" }],
      tab: "tab",
      status: "agent",
      controlling: false,
      error: null,
      pending: false,
      frame: frame(1),
    };
    const core = createScriptedCore({
      values: (topic) => (topic.topic === "browserView" ? view : undefined),
    });
    render(
      core.wrap(
        <AgentBrowserPanel
          workspaceId="workspace"
          id="browser-panel"
          binding={binding}
          onRefresh={() => {}}
        />
      )
    );
    await screen.findByDisplayValue("example.com");
    await waitFor(() => expect(mock.images.length).toBeGreaterThan(0));
    act(() => {
      mock.images.at(-1)?.emit("load");
    });
    // The core's take_control was refused: the agent's action still runs, and its stream goes on.
    act(() => {
      view = { ...view, error: "busy" };
      core.changed("browserView");
    });
    const notice =
      "The agent's last browser action hasn't finished. Reconnect in a moment; if it stays stuck, close the browser and ask the agent to open it again.";
    await waitFor(() => expect(screen.getByRole("alert")).toHaveTextContent(notice));
    act(() => {
      view = { ...view, frame: frame(2) };
      core.changed("browserView");
    });
    await waitFor(() => expect(screen.getByRole("alert")).toHaveTextContent(notice));
    expect(screen.queryByRole("button", { name: "Reconnect" })).toBeNull();
    expect(screen.queryByRole("button", { name: "Close browser" })).toBeNull();
    expect(screen.getByText("Agent controlling")).toBeInTheDocument();
  } finally {
    mock.restore();
  }
});

it("shows only the current participant's browser after switching, and asks the core to read it again", async () => {
  const binding = {
    agent_id: "agent",
    session_id: "old-session",
    status: "ready",
    control: "agent" as const,
    busy: false,
    updated_at: "2026-09-28T00:00:00Z",
  };
  // What the core has read for each participant; none yet is null.
  const read = new Map<string, unknown>([["old-participant", { browser: binding }]]);
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "sessionBrowser"
        ? (read.get(String(topic.participant)) ?? null)
        : undefined,
  });
  const { result, rerender, unmount } = renderHook(
    ({ participant }) =>
      useSessionBrowser(true, "workspace", "conversation", participant),
    {
      initialProps: { participant: "old-participant" },
      wrapper: ({ children }: { children: ReactNode }) => core.wrap(children),
    }
  );
  await waitFor(() => expect(result.current.browser).toEqual(binding));

  rerender({ participant: "new-participant" });
  await act(async () => {});
  expect(result.current.browser).toBeUndefined();
  act(() => {
    read.set("new-participant", { browser: null });
    core.changed("sessionBrowser");
  });
  await act(async () => {});
  expect(result.current.browser).toBeUndefined();

  result.current.refresh();
  await waitFor(() =>
    expect(core.sentTo("sessionBrowser.refresh")).toEqual([
      {
        workspace: "workspace",
        conversation: "conversation",
        participant: "new-participant",
      },
    ])
  );
  unmount();
});

it("keeps reading the conversation's participant while its status clears for a send", async () => {
  const binding = {
    agent_id: "agent",
    session_id: "session",
    status: "ready",
    control: "agent" as const,
    busy: false,
    updated_at: "2026-09-28T00:00:00Z",
  };
  const subscribed: Record<string, unknown>[] = [];
  const unsubscribed: Record<string, unknown>[] = [];
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "sessionBrowser" ? { browser: binding } : undefined,
    onSubscribe: (topic) => subscribed.push(topic),
    onUnsubscribe: (topic) => unsubscribed.push(topic),
  });
  const { result, rerender, unmount } = renderHook(
    ({ participant }: { participant: string | undefined }) =>
      useSessionBrowser(true, "workspace", "conversation", participant),
    {
      initialProps: { participant: "participant" as string | undefined },
      wrapper: ({ children }: { children: ReactNode }) => core.wrap(children),
    }
  );
  await waitFor(() => expect(result.current.browser).toEqual(binding));

  // The member sends: the participant's status clears, then comes back.
  rerender({ participant: undefined });
  await act(async () => {});
  expect(result.current.browser).toEqual(binding);
  rerender({ participant: "participant" });
  await act(async () => {});
  expect(result.current.browser).toEqual(binding);
  expect(subscribed).toEqual([
    {
      topic: "sessionBrowser",
      workspace: "workspace",
      conversation: "conversation",
      participant: "participant",
    },
  ]);
  expect(unsubscribed).toEqual([]);
  unmount();
});

it("goes to a typed address only while the reader controls the tab, and moves between floating and docked", async () => {
  const binding = {
    agent_id: "agent",
    session_id: "session",
    status: "ready",
    control: "agent" as const,
    busy: false,
    updated_at: "2026-09-28T00:00:00.000000Z",
  };
  let view: Record<string, unknown> = {
    tabs: [{ tab_id: "tab", title: "Blank", url: "about:blank" }],
    tab: "tab",
    status: "agent",
    controlling: false,
    error: null,
    pending: false,
    frame: null,
  };
  const core = createScriptedCore({
    values: (topic) => (topic.topic === "browserView" ? view : undefined),
    calls: () => null,
  });
  const places: string[] = [];
  render(
    core.wrap(
      <AgentBrowserPanel
        workspaceId="workspace"
        id="browser-panel"
        binding={binding}
        onRefresh={() => {}}
        place="floating"
        onPlace={(place) => places.push(place)}
      />
    )
  );
  const address = await screen.findByRole("textbox", { name: "Address" });
  // A blank tab shows no address; the agent's tab takes none from the reader.
  expect(address).toHaveValue("");
  expect(address).toHaveAttribute("readonly");
  expect(address).toHaveAttribute("placeholder", "Take control to enter an address");
  // Before any frame arrives, a settled blank tab explains no page is open yet.
  expect(screen.getByText("No page open yet")).toBeInTheDocument();
  expect(
    screen.getByText(
      "The agent hasn't opened a page. Take control to open one yourself."
    )
  ).toBeInTheDocument();

  act(() => {
    view = { ...view, controlling: true, status: "human" };
    core.changed("browserView");
  });
  await waitFor(() => expect(address).not.toHaveAttribute("readonly"));
  // Taking control of it goes straight to its address bar.
  await waitFor(() => expect(address).toHaveFocus());
  expect(
    screen.getByText("Enter an address above to open a page.")
  ).toBeInTheDocument();
  // Once a real frame arrives, the opaque about:blank overlay must never cover it.
  act(() => {
    view = { ...view, frame: frame(1) };
    core.changed("browserView");
  });
  await waitFor(() => expect(screen.queryByText("No page open yet")).toBeNull());
  fireEvent.change(address, { target: { value: "javascript:alert(1)" } });
  fireEvent.submit(address.closest("form")!);
  await screen.findByText("Enter an http or https address.");
  fireEvent.change(address, { target: { value: "docs.example.com/start" } });
  fireEvent.submit(address.closest("form")!);
  await waitFor(() =>
    expect(core.sentTo("browserView.input")).toEqual([
      expect.objectContaining({
        input: { type: "navigate", url: "https://docs.example.com/start" },
      }),
    ])
  );
  expect(screen.queryByText("Enter an http or https address.")).toBeNull();

  await userEvent.click(screen.getByRole("button", { name: "Dock to sidebar" }));
  await userEvent.click(screen.getByRole("button", { name: "Hide browser" }));
  expect(places).toEqual(["docked", "closed"]);
});

it("clears uncommitted invalid address draft and alert when control returns to the agent", async () => {
  const binding = {
    agent_id: "agent",
    session_id: "session",
    status: "ready",
    control: "human" as const,
    busy: false,
    updated_at: "2026-09-28T00:00:00.000000Z",
  };
  let view: Record<string, unknown> = {
    tabs: [{ tab_id: "tab", title: "Example", url: "https://example.com/path" }],
    tab: "tab",
    status: "human",
    controlling: true,
    error: null,
    pending: false,
    frame: frame(1),
  };
  const core = createScriptedCore({
    values: (topic) => (topic.topic === "browserView" ? view : undefined),
    calls: () => null,
  });
  render(
    core.wrap(
      <AgentBrowserPanel
        workspaceId="workspace"
        id="browser-panel"
        binding={binding}
        onRefresh={() => {}}
      />
    )
  );

  const address = await screen.findByRole("textbox", { name: "Address" });
  expect(address).toHaveValue("https://example.com/path");
  fireEvent.change(address, { target: { value: "javascript:alert(1)" } });
  fireEvent.submit(address.closest("form")!);
  await screen.findByText("Enter an http or https address.");

  act(() => {
    view = { ...view, controlling: false, status: "agent" };
    core.changed("browserView");
  });

  await waitFor(() =>
    expect(screen.queryByText("Enter an http or https address.")).toBeNull()
  );
  expect(address).toHaveAttribute("readonly");
  expect(address).toHaveValue("example.com/path");
});

it("refreshes and calls onClosed once when the browser view reports it is already closed", async () => {
  const binding = {
    agent_id: "agent",
    session_id: "session",
    status: "ready",
    control: "agent" as const,
    busy: false,
    updated_at: "2026-09-28T00:00:00.000000Z",
  };
  let view: Record<string, unknown> = {
    tabs: [],
    tab: "",
    status: "loading",
    controlling: false,
    error: null,
    pending: false,
    frame: null,
  };
  const core = createScriptedCore({
    values: (topic) => (topic.topic === "browserView" ? view : undefined),
    calls: () => ({ closed: false }),
  });
  let refreshed = 0;
  let closedCount = 0;
  render(
    core.wrap(
      <AgentBrowserPanel
        workspaceId="workspace"
        id="browser-panel"
        binding={binding}
        onRefresh={() => {
          refreshed += 1;
        }}
        onClosed={() => {
          closedCount += 1;
        }}
      />
    )
  );
  expect(refreshed).toBe(0);
  expect(closedCount).toBe(0);

  act(() => {
    view = { ...view, status: "disconnected", closed: true };
    core.changed("browserView");
  });

  await waitFor(() => {
    expect(refreshed).toBe(1);
    expect(closedCount).toBe(1);
  });
});

it("sizes the floating window to its content: as wide as asked, narrower where the chat is too short", () => {
  const area = { width: 1400, height: 900, top: 44 };
  const shape = { chrome: 100, ratio: 16 / 9 };
  // Its height is its content's: what is not the screen, and the screen at the window's width.
  expect(placeWindow({ x: 600, y: 0, width: 720 }, area, shape)).toEqual({
    x: 600,
    y: 60,
    width: 720,
    height: 505,
  });
  // Taller content (the reader took control) in a short chat: narrower, all of it inside, under the header.
  const short = { ...area, height: 500 };
  const placed = placeWindow({ x: 600, y: 200, width: 720 }, short, {
    chrome: 200,
    ratio: 16 / 9,
  });
  expect(placed.y).toBe(60);
  expect(placed.y + placed.height).toBeCloseTo(short.height - 16);
  expect(placed.width).toBeLessThan(720);
});

it("useBrowserStream keeps the latest pending frame during decode and ignores late decodes after tab switch", () => {
  type FakeImg = {
    src: string;
    naturalWidth: number;
    naturalHeight: number;
    listeners: Record<string, Array<() => void>>;
    addEventListener: (type: string, cb: () => void) => void;
    emit: (type: "load" | "error") => void;
  };
  const images: FakeImg[] = [];
  class MockImage {
    src = "";
    naturalWidth = 1280;
    naturalHeight = 720;
    listeners: Record<string, Array<() => void>> = {};
    constructor() {
      images.push(this);
    }
    addEventListener(type: string, cb: () => void) {
      (this.listeners[type] ??= []).push(cb);
    }
    emit(type: "load" | "error") {
      for (const cb of this.listeners[type] ?? []) cb();
    }
  }
  vi.stubGlobal("Image", MockImage);

  const drawImage = vi.fn();
  const clearRect = vi.fn();
  const fakeCanvas = {
    width: 1280,
    height: 720,
    style: { aspectRatio: "" },
    getContext: () => ({ drawImage, clearRect }),
  } as unknown as HTMLCanvasElement;

  try {
    const { result, rerender, unmount } = renderHook(
      ({
        f,
        tab,
      }: {
        f: { seq: number; data: string; width: number; height: number } | null;
        tab: string;
      }) => useBrowserStream(f, tab),
      {
        initialProps: {
          f: { seq: 1, data: "F1", width: 1280, height: 720 } as {
            seq: number;
            data: string;
            width: number;
            height: number;
          } | null,
          tab: "t1",
        },
      }
    );
    (result.current.canvas as { current: HTMLCanvasElement | null }).current =
      fakeCanvas;

    expect(images).toHaveLength(1);
    expect(images[0]!.src).toContain("F1");
    expect(result.current.presented).toBe(false);

    // While F1 is decoding, F2 and F3 arrive: F3 replaces F2 in pending slot.
    rerender({ f: { seq: 2, data: "F2", width: 1280, height: 720 }, tab: "t1" });
    rerender({ f: { seq: 3, data: "F3", width: 1280, height: 720 }, tab: "t1" });
    expect(images).toHaveLength(1);

    // F1 finishes -> draws F1 and immediately starts decoding F3 (never drops final frame).
    act(() => {
      images[0]!.emit("load");
    });
    expect(drawImage).toHaveBeenCalledTimes(1);
    expect(result.current.presented).toBe(true);
    expect(images).toHaveLength(2);
    expect(images[1]!.src).toContain("F3");

    // F3 finishes -> draws F3.
    act(() => {
      images[1]!.emit("load");
    });
    expect(drawImage).toHaveBeenCalledTimes(2);

    // Start decoding F4 on t1, then switch to t2 before F4 finishes.
    rerender({ f: { seq: 4, data: "F4-OLD", width: 1280, height: 720 }, tab: "t1" });
    expect(images).toHaveLength(3);
    rerender({ f: null, tab: "t2" });
    expect(clearRect).toHaveBeenCalled();
    expect(result.current.presented).toBe(false);

    // Late onload of F4 from t1 must NOT draw or mark presented on t2.
    act(() => {
      images[2]!.emit("load");
    });
    expect(drawImage).toHaveBeenCalledTimes(2);
    expect(result.current.presented).toBe(false);

    // First frame of t2 decodes and presents.
    rerender({ f: { seq: 5, data: "T2-F1", width: 1280, height: 720 }, tab: "t2" });
    expect(images).toHaveLength(4);
    act(() => {
      images[3]!.emit("load");
    });
    expect(drawImage).toHaveBeenCalledTimes(3);
    expect(result.current.presented).toBe(true);
    expect(result.current.viewport.current).toEqual({ width: 1280, height: 720 });

    // Resolution change (1920x1080) arrives: viewport MUST stay at 1280x720 until onload draws it.
    rerender({ f: { seq: 6, data: "T2-BIG", width: 1920, height: 1080 }, tab: "t2" });
    expect(result.current.viewport.current).toEqual({ width: 1280, height: 720 });
    act(() => {
      images[4]!.naturalWidth = 1920;
      images[4]!.naturalHeight = 1080;
      images[4]!.emit("load");
    });
    expect(result.current.viewport.current).toEqual({ width: 1920, height: 1080 });

    // First-frame decode error on tab t3 must keep presented=false and recover on next frame.
    rerender({ f: { seq: 7, data: "T3-BAD", width: 1280, height: 720 }, tab: "t3" });
    expect(result.current.presented).toBe(false);
    act(() => {
      images[5]!.emit("error");
    });
    expect(result.current.presented).toBe(false);
    rerender({ f: { seq: 8, data: "T3-GOOD", width: 1280, height: 720 }, tab: "t3" });
    expect(images).toHaveLength(7);
    act(() => {
      images[6]!.emit("load");
    });
    expect(result.current.presented).toBe(true);
    unmount();
  } finally {
    vi.unstubAllGlobals();
  }
});

it("BrowserScreen blocks input before first frame, prevents wheel default, throttles move at 33ms, and releases mouse on blur/cancel", () => {
  const sent: BrowserViewInput[] = [];
  const canvasRef = { current: null as HTMLCanvasElement | null };
  const viewportRef = { current: { width: 1280, height: 720 } };
  let now = 1000;
  const clockSpy = vi.spyOn(uiClock, "monotonic").mockImplementation(() => now);

  try {
    const { rerender } = render(
      <BrowserScreen
        canvas={canvasRef}
        controlling={true}
        hasFrame={false}
        send={(input) => sent.push(input)}
        viewport={viewportRef}
      />
    );
    const canvas = screen.getByLabelText(
      "Remote browser. Take control to use the mouse and keyboard."
    );
    canvas.getBoundingClientRect = () =>
      ({
        left: 0,
        top: 0,
        width: 640,
        height: 360,
        right: 640,
        bottom: 360,
        x: 0,
        y: 0,
        toJSON: () => {},
      }) as DOMRect;
    canvas.setPointerCapture = vi.fn();
    canvas.releasePointerCapture = vi.fn();
    canvas.hasPointerCapture = vi.fn(() => false);

    // Before first frame presents, pointer/keyboard/wheel events are blocked.
    fireEvent.pointerDown(canvas, {
      pointerId: 1,
      button: 0,
      buttons: 1,
      clientX: 100,
      clientY: 100,
    });
    fireEvent.keyDown(canvas, { key: "a", code: "KeyA" });
    const blockedWheel = new WheelEvent("wheel", { deltaY: 120, cancelable: true });
    canvas.dispatchEvent(blockedWheel);
    expect(sent).toEqual([]);
    expect(blockedWheel.defaultPrevented).toBe(false);

    // Once frame is presented, inputs flow.
    rerender(
      <BrowserScreen
        canvas={canvasRef}
        controlling={true}
        hasFrame={true}
        send={(input) => sent.push(input)}
        viewport={viewportRef}
      />
    );
    const wheel = new WheelEvent("wheel", { deltaY: 120, cancelable: true });
    canvas.dispatchEvent(wheel);
    expect(wheel.defaultPrevented).toBe(true);
    expect(sent.at(-1)).toMatchObject({ type: "mouseWheel", deltaY: 120 });

    // Move throttle is 33ms: 20ms apart is skipped, 40ms apart goes through.
    fireEvent.pointerMove(canvas, { clientX: 10, clientY: 10, buttons: 0 });
    now += 20;
    fireEvent.pointerMove(canvas, { clientX: 20, clientY: 20, buttons: 0 });
    now += 20;
    fireEvent.pointerMove(canvas, { clientX: 30, clientY: 30, buttons: 0 });
    const moves = sent.filter((i) => i.type === "mouseMoved");
    expect(moves).toHaveLength(2);

    // pointerDown followed by window blur releases the held mouse button + modifiers;
    // subsequent pointerUp for the same pointerId must NOT emit a duplicate mouseReleased.
    sent.length = 0;
    fireEvent.pointerDown(canvas, {
      pointerId: 1,
      button: 0,
      buttons: 1,
      clientX: 100,
      clientY: 100,
    });
    act(() => {
      window.dispatchEvent(new Event("blur"));
    });
    fireEvent.pointerUp(canvas, {
      pointerId: 1,
      button: 0,
      buttons: 0,
      clientX: 100,
      clientY: 100,
    });
    expect(
      sent.filter(
        (i) => i.type === "mouseReleased" && i.button === "left" && i.buttons === 0
      )
    ).toHaveLength(1);
    expect(sent.filter((i) => i.type === "keyUp")).toHaveLength(4);

    // lostpointercapture uses held coordinates (ignoring event 0,0) and ignores mismatched pointerId.
    sent.length = 0;
    fireEvent.pointerDown(canvas, {
      pointerId: 3,
      button: 0,
      buttons: 1,
      clientX: 320,
      clientY: 180,
    });
    fireEvent.lostPointerCapture(canvas, { pointerId: 99, clientX: 0, clientY: 0 });
    expect(sent.filter((i) => i.type === "mouseReleased")).toHaveLength(0);
    fireEvent.lostPointerCapture(canvas, { pointerId: 3, clientX: 0, clientY: 0 });
    expect(sent.filter((i) => i.type === "mouseReleased")).toEqual([
      expect.objectContaining({
        type: "mouseReleased",
        x: 640,
        y: 360,
        button: "left",
        buttons: 0,
      }),
    ]);

    // pointerDown followed by pointerCancel releases the held mouse button.
    sent.length = 0;
    fireEvent.pointerDown(canvas, {
      pointerId: 2,
      button: 0,
      buttons: 1,
      clientX: 120,
      clientY: 120,
    });
    // Secondary pointer while pointer 2 is held must be ignored (multi-pointer guard).
    fireEvent.pointerDown(canvas, {
      pointerId: 9,
      button: 0,
      buttons: 1,
      clientX: 500,
      clientY: 300,
    });
    now += 40;
    fireEvent.pointerMove(canvas, {
      pointerId: 9,
      clientX: 520,
      clientY: 320,
      buttons: 1,
    });
    fireEvent.pointerUp(canvas, {
      pointerId: 9,
      button: 0,
      buttons: 0,
      clientX: 520,
      clientY: 320,
    });
    expect(sent.filter((i) => i.type === "mousePressed")).toHaveLength(1);
    expect(sent.filter((i) => i.type === "mouseReleased")).toHaveLength(0);
    fireEvent.pointerCancel(canvas, { pointerId: 2, clientX: 120, clientY: 120 });
    expect(sent.filter((i) => i.type === "mouseReleased")).toHaveLength(1);

    // Active -> dialogOpen releases held pointer + modifiers even when NO mouse button is held.
    rerender(
      <BrowserScreen
        canvas={canvasRef}
        controlling={true}
        dialogOpen={false}
        hasFrame={true}
        send={(input) => sent.push(input)}
        tab="t1"
        viewport={viewportRef}
      />
    );
    sent.length = 0;
    rerender(
      <BrowserScreen
        canvas={canvasRef}
        controlling={true}
        dialogOpen={true}
        hasFrame={true}
        send={(input) => sent.push(input)}
        tab="t1"
        viewport={viewportRef}
      />
    );
    expect(sent.filter((i) => i.type === "keyUp")).toHaveLength(4);
    const beforeBlocked = sent.length;
    fireEvent.pointerDown(canvas, {
      pointerId: 5,
      button: 0,
      buttons: 1,
      clientX: 50,
      clientY: 50,
    });
    fireEvent.keyDown(canvas, { key: "a", code: "KeyA" });
    expect(sent).toHaveLength(beforeBlocked);
  } finally {
    clockSpy.mockRestore();
  }
});

it("keeps handoff_pending inline in chat instead of auto-floating, and opens inline from header trigger", async () => {
  const handoffBinding = {
    agent_id: "agent-inline",
    session_id: "session-inline",
    status: "ready",
    control: "handoff_pending" as const,
    busy: false,
    updated_at: "2026-12-29T00:00:00.000000Z",
  };
  const core = createScriptedCore({
    values: (topic) => {
      if (topic.topic === "sessionBrowser") return { browser: handoffBinding };
      if (topic.topic === "browserView")
        return {
          tabs: [{ tab_id: "t1", title: "Login", url: "https://example.com" }],
          tab: "t1",
          status: "waiting",
          controlling: false,
          error: null,
          pending: false,
          frame: frame(1),
        };
      return undefined;
    },
    calls: () => null,
  });

  render(
    core.wrap(
      <ConversationView
        actions={{
          discard: () => {},
          refresh: () => {},
          removeAttachment: () => {},
          retry: () => {},
          retryAttachment: () => {},
          send: () => {},
          setDraft: () => {},
        }}
        conversationId="cnv_inline"
        draftSource={fixedDraftSource("")}
        groupId="grp_1"
        live={true}
        state={{
          activity: undefined,
          assistantDraft: undefined,
          awaitingReply: false,
          awaitingSince: undefined,
          awaitingTimedOut: false,
          connection: "live",
          conversation: {
            id: "cnv_inline",
            group_id: "grp_1",
            kind: "user_chat",
            status: "active",
            title: "Inline test",
            updated_at: 1,
          },
          draftAttachments: [],
          errorKind: undefined,
          lastBackoffMs: 0,
          messages: [],
          serverMessages: [],
          participantStatus: {
            conversationId: "cnv_inline",
            participantId: "part_1",
            state: "active",
            status: "working",
            updatedAt: 1,
          },
          pending: [],
          status: "ready",
          syncWarning: undefined,
        }}
        surfaceActive={true}
        workspaceId="wsp_inline"
      />
    )
  );

  // Cardless handoff_pending mounts inline at chat tail and never auto-floats.
  await screen.findByTestId("agent-browser-inline-tail");
  expect(document.querySelector("[data-agent-browser-floating]")).toBeNull();

  // Clicking header trigger closes inline, and clicking again re-opens inline (not floating).
  const trigger = screen.getByRole("button", { name: "Cloud browser" });
  await userEvent.click(trigger);
  await waitFor(() =>
    expect(screen.queryByTestId("agent-browser-inline-tail")).toBeNull()
  );
  expect(document.querySelector("[data-agent-browser-floating]")).toBeNull();

  await userEvent.click(trigger);
  await screen.findByTestId("agent-browser-inline-tail");
  expect(document.querySelector("[data-agent-browser-floating]")).toBeNull();

  // Only explicit Pop out moves it to floating.
  await userEvent.click(screen.getByRole("button", { name: "Pop out" }));
  await waitFor(() =>
    expect(document.querySelector("[data-agent-browser-floating]")).not.toBeNull()
  );

  // Closing the floating window returns to inline tail in chat instead of disconnecting.
  await userEvent.click(screen.getByRole("button", { name: "Hide browser" }));
  await screen.findByTestId("agent-browser-inline-tail");
  expect(document.querySelector("[data-agent-browser-floating]")).toBeNull();
});

it("renders inline dialog bar while controlling and sends prompt empty string verbatim", async () => {
  const mock = installMockImageAndCanvas();
  try {
    const binding = {
      agent_id: "agent-dlg",
      session_id: "session-dlg",
      status: "ready",
      control: "human" as const,
      busy: false,
      updated_at: "2026-12-29T00:00:00.000000Z",
    };
    let view: Record<string, unknown> = {
      tabs: [{ tab_id: "t1", title: "Page", url: "https://example.com" }],
      tab: "t1",
      status: "human",
      controlling: true,
      error: null,
      pending: false,
      dialog: { id: "d1", type: "alert", message: "Saved!", default_prompt: null },
      frame: frame(1),
    };
    let inputResult: boolean | null = true;
    const core = createScriptedCore({
      values: (topic) => (topic.topic === "browserView" ? view : undefined),
      calls: (name) =>
        name === "browserView.input"
          ? inputResult
          : name === "browserView.dialog"
            ? { closed: false }
            : null,
    });
    render(
      core.wrap(
        <AgentBrowserPanel
          workspaceId="workspace"
          id="browser-dlg"
          binding={binding}
          onRefresh={() => {}}
        />
      )
    );
    await waitFor(() => expect(mock.images.length).toBeGreaterThan(0));
    act(() => {
      mock.images.at(-1)?.emit("load");
    });
    // Alert dialog: bar is shown, text paste bar is hidden, only OK button present.
    const bar = await screen.findByTestId("agent-browser-dialog-bar");
    expect(bar).toHaveTextContent("Saved!");
    expect(within(bar).queryByRole("button", { name: "Cancel" })).toBeNull();
    expect(text()).toBeNull();
    await userEvent.click(within(bar).getByRole("button", { name: "OK" }));
    expect(core.sentTo("browserView.dialog").at(-1)).toMatchObject({
      tab: "t1",
      dialogId: "d1",
      action: "accept",
    });

    // Prompt dialog: clearing input and clicking OK sends promptText: "" verbatim.
    act(() => {
      view = {
        ...view,
        dialog: { id: "d2", type: "prompt", message: "Name?", default_prompt: "Alice" },
      };
      core.changed("browserView");
    });
    const promptInput = await screen.findByRole("textbox", {
      name: "Dialog response",
    });
    expect(promptInput).toHaveValue("Alice");
    fireEvent.change(promptInput, { target: { value: "" } });
    await userEvent.click(within(bar).getByRole("button", { name: "OK" }));
    expect(core.sentTo("browserView.dialog").at(-1)).toMatchObject({
      tab: "t1",
      dialogId: "d2",
      action: "accept",
      promptText: "",
    });

    // Closing dialog with restoredText repopulates the bottom text input bar once (even across remounts).
    act(() => {
      view = {
        ...view,
        dialog: null,
        restoredText: "unsent-text",
        restoredTab: "t1",
        restoredTextSeq: 1,
      };
      core.changed("browserView");
    });
    await waitFor(() => expect(text()).toHaveValue("unsent-text"));
    expect(core.sentTo("browserView.ackRestoredText")).toContainEqual(
      expect.objectContaining({ seq: 1 })
    );

    // If Core rejects browserView.input (returns false or legacy null), the draft MUST NOT be cleared.
    inputResult = false;
    fireEvent.submit(text()!.closest("form")!);
    await waitFor(() => expect(core.sentTo("browserView.input")).toHaveLength(1));
    expect(text()).toHaveValue("unsent-text");
    inputResult = null;
    fireEvent.submit(text()!.closest("form")!);
    await waitFor(() => expect(core.sentTo("browserView.input")).toHaveLength(2));
    expect(text()).toHaveValue("unsent-text");
    inputResult = true;

    // Submitting text > 4096 chars keeps the draft and shows an explicit notice without sending.
    const tooLong = "x".repeat(4097);
    fireEvent.change(text()!, { target: { value: tooLong } });
    fireEvent.submit(text()!.closest("form")!);
    await screen.findByText(/max 4096 characters/i);
    expect(text()).toHaveValue(tooLong);
    expect(core.sentTo("browserView.input")).toHaveLength(2);
  } finally {
    mock.restore();
  }
});

it("shows explicit decode error with reconnect retry when first frame fails to decode", async () => {
  const mock = installMockImageAndCanvas();
  try {
    const binding = {
      agent_id: "agent-decode-err",
      session_id: "session-decode-err",
      status: "ready",
      control: "agent" as const,
      busy: false,
      updated_at: "2026-12-29T00:00:00.000000Z",
    };
    const core = createScriptedCore({
      values: (topic) =>
        topic.topic === "browserView"
          ? {
              tabs: [{ tab_id: "t1", title: "Page", url: "https://example.com" }],
              tab: "t1",
              status: "agent",
              controlling: false,
              error: null,
              pending: false,
              frame: frame(1),
            }
          : undefined,
      calls: () => null,
    });
    render(
      core.wrap(
        <AgentBrowserPanel
          workspaceId="workspace"
          id="browser-decode-err"
          binding={binding}
          onRefresh={() => {}}
        />
      )
    );
    await waitFor(() => expect(mock.images.length).toBeGreaterThan(0));
    act(() => {
      mock.images.at(-1)?.emit("error");
    });
    await screen.findByText(
      "Couldn’t show the browser view. Reload the page or try again."
    );
    await userEvent.click(screen.getByRole("button", { name: "Reconnect" }));
    expect(core.sentTo("browserView.reconnect")).toHaveLength(1);
  } finally {
    mock.restore();
  }
});

it("dismisses auto-opened fallback panel for browser A when a conflicting pending card B arrives", async () => {
  const bindingA = {
    agent_id: "agent-auto-a",
    session_id: "session-auto-a",
    status: "ready",
    control: "handoff_pending" as const,
    busy: false,
    updated_at: "2026-12-29T00:00:00.000000Z",
  };
  let requests: Array<Record<string, unknown>> = [];
  const core = createScriptedCore({
    values: (topic) => {
      if (topic.topic === "sessionBrowser") return { browser: bindingA };
      if (topic.topic === "agentRequests") return { requests };
      if (topic.topic === "browserView")
        return {
          tabs: [{ tab_id: "t1", title: "A", url: "https://a.example.com" }],
          tab: "t1",
          status: "waiting",
          controlling: false,
          error: null,
          pending: false,
          frame: frame(1),
        };
      return undefined;
    },
    calls: () => null,
  });

  render(
    core.wrap(
      <ConversationView
        actions={{
          discard: () => {},
          refresh: () => {},
          removeAttachment: () => {},
          retry: () => {},
          retryAttachment: () => {},
          send: () => {},
          setDraft: () => {},
        }}
        conversationId="cnv_conflict"
        draftSource={fixedDraftSource("")}
        groupId="grp_1"
        live={true}
        state={{
          activity: undefined,
          assistantDraft: undefined,
          awaitingReply: false,
          awaitingSince: undefined,
          awaitingTimedOut: false,
          connection: "live",
          conversation: {
            id: "cnv_conflict",
            group_id: "grp_1",
            kind: "user_chat",
            status: "active",
            title: "Conflict test",
            updated_at: 1,
          },
          draftAttachments: [],
          errorKind: undefined,
          lastBackoffMs: 0,
          messages: [],
          serverMessages: [],
          participantStatus: {
            conversationId: "cnv_conflict",
            participantId: "part_1",
            state: "active",
            status: "working",
            updatedAt: 1,
          },
          pending: [],
          status: "ready",
          syncWarning: undefined,
        }}
        surfaceActive={true}
        workspaceId="wsp_conflict"
      />
    )
  );

  // Legacy handoff_pending auto-opens A inline first.
  await screen.findByTestId("agent-browser-inline-tail");

  // Conflicting pending card B arrives while sessionBrowser still reports A -> A's auto fallback is immediately withdrawn.
  act(() => {
    requests = [
      {
        id: "req-b-conflict",
        type: "browser_control",
        status: "pending",
        createdAt: 2,
        expiresAt: null,
        browser: {
          agentId: "agent-b",
          sessionId: "session-b",
          url: "https://b.example.com",
          title: "B",
        },
      },
    ];
    core.changed("agentRequests");
  });
  await waitFor(() =>
    expect(screen.queryByTestId("agent-browser-inline-tail")).toBeNull()
  );
  expect(core.sentTo("sessionBrowser.refresh").length).toBeGreaterThan(0);
});

it("collapses per request id, defaults new request on same browser to expanded, and suppresses stale fallback on mismatched card", async () => {
  const binding = {
    agent_id: "agent-card",
    session_id: "session-card",
    status: "ready",
    control: "handoff_pending" as const,
    busy: false,
    updated_at: "2026-12-29T00:00:00.000000Z",
  };
  let requests: Array<Record<string, unknown>> = [
    {
      id: "req-browser-1",
      type: "browser_control",
      status: "pending",
      createdAt: 1,
      expiresAt: null,
      browser: {
        agentId: "agent-card",
        sessionId: "session-card",
        url: "https://example.com",
        title: "Example",
      },
    },
  ];
  const core = createScriptedCore({
    values: (topic) => {
      if (topic.topic === "sessionBrowser") return { browser: binding };
      if (topic.topic === "agentRequests") return { requests };
      if (topic.topic === "browserView")
        return {
          tabs: [{ tab_id: "t1", title: "Example", url: "https://example.com" }],
          tab: "t1",
          status: "waiting",
          controlling: false,
          error: null,
          pending: false,
          frame: frame(1),
        };
      return undefined;
    },
    calls: () => null,
  });

  render(
    core.wrap(
      <ConversationView
        actions={{
          discard: () => {},
          refresh: () => {},
          removeAttachment: () => {},
          retry: () => {},
          retryAttachment: () => {},
          send: () => {},
          setDraft: () => {},
        }}
        conversationId="cnv_card"
        draftSource={fixedDraftSource("")}
        groupId="grp_1"
        live={true}
        state={{
          activity: undefined,
          assistantDraft: undefined,
          awaitingReply: false,
          awaitingSince: undefined,
          awaitingTimedOut: false,
          connection: "live",
          conversation: {
            id: "cnv_card",
            group_id: "grp_1",
            kind: "user_chat",
            status: "active",
            title: "Card test",
            updated_at: 1,
          },
          draftAttachments: [],
          errorKind: undefined,
          lastBackoffMs: 0,
          messages: [],
          serverMessages: [],
          participantStatus: {
            conversationId: "cnv_card",
            participantId: "part_1",
            state: "active",
            status: "working",
            updatedAt: 1,
          },
          pending: [],
          status: "ready",
          syncWarning: undefined,
        }}
        surfaceActive={true}
        workspaceId="wsp_card"
      />
    )
  );

  // Matching pending browser_control card renders inline initially.
  await screen.findByTestId("agent-browser-inline-card");
  const trigger = screen.getByRole("button", { name: "Cloud browser" });
  expect(trigger).toHaveAttribute("aria-expanded", "true");

  // Click 1 collapses req-browser-1 back to compact card.
  await userEvent.click(trigger);
  await waitFor(() =>
    expect(screen.queryByTestId("agent-browser-inline-card")).toBeNull()
  );
  expect(trigger).toHaveAttribute("aria-expanded", "false");

  // A new request (req-browser-2) on the SAME browserKey defaults to expanded!
  act(() => {
    requests = [
      {
        id: "req-browser-2",
        type: "browser_control",
        status: "pending",
        createdAt: 2,
        expiresAt: null,
        browser: {
          agentId: "agent-card",
          sessionId: "session-card",
          url: "https://example.com/2",
          title: "Example 2",
        },
      },
    ];
    core.changed("agentRequests");
  });
  await screen.findByTestId("agent-browser-inline-card");
  expect(trigger).toHaveAttribute("aria-expanded", "true");

  // Collapse req-browser-2, then a mismatched pending request (other agent) arrives ->
  // stale browser fallback MUST NOT auto-open and refreshBrowser is called.
  await userEvent.click(trigger);
  await waitFor(() =>
    expect(screen.queryByTestId("agent-browser-inline-card")).toBeNull()
  );
  act(() => {
    requests = [
      {
        id: "req-browser-other",
        type: "browser_control",
        status: "pending",
        createdAt: 3,
        expiresAt: null,
        browser: {
          agentId: "agent-other",
          sessionId: "session-other",
          url: "https://other.example.com",
          title: "Other",
        },
      },
    ];
    core.changed("agentRequests");
  });
  await waitFor(() =>
    expect(core.sentTo("sessionBrowser.refresh").length).toBeGreaterThan(0)
  );
  expect(screen.queryByTestId("agent-browser-inline-tail")).toBeNull();
  expect(document.querySelector("[data-agent-browser-floating]")).toBeNull();
});

it("omits the Cloud browser header trigger and dead-end inline Hide button on Home while keeping pop-out return and sync-paused status", async () => {
  const binding = {
    agent_id: "agent-home",
    session_id: "session-home",
    status: "ready",
    control: "handoff_pending" as const,
    busy: false,
    updated_at: "2026-12-30T00:00:00.000000Z",
  };
  const core = createScriptedCore({
    values: (topic) => {
      if (topic.topic === "sessionBrowser") return { browser: binding };
      if (topic.topic === "browserView") {
        return {
          tabs: [
            {
              tab_id: "tab-1",
              title: "Dashboard",
              url: "https://status.example.com",
            },
          ],
          tab: "tab-1",
          status: "agent",
          controlling: false,
          error: null,
          pending: false,
          frame: null,
        };
      }
      return undefined;
    },
    calls: () => null,
  });

  const baseState = {
    activity: undefined,
    assistantDraft: undefined,
    awaitingReply: false,
    awaitingSince: undefined,
    awaitingTimedOut: false,
    connection: "live" as const,
    conversation: {
      id: "cnv_home",
      group_id: "grp_home",
      kind: "user_chat" as const,
      status: "active" as const,
      title: "Home",
      updated_at: 1,
    },
    draftAttachments: [],
    errorKind: undefined,
    lastBackoffMs: 0,
    messages: [],
    serverMessages: [],
    participantStatus: {
      conversationId: "cnv_home",
      participantId: "part_home",
      state: "active" as const,
      status: "working",
      updatedAt: 1,
    },
    pending: [],
    status: "ready" as const,
    syncWarning: undefined as "stale" | undefined,
  };
  const actions = {
    discard: () => {},
    refresh: () => {},
    removeAttachment: () => {},
    retry: () => {},
    retryAttachment: () => {},
    send: () => {},
    setDraft: () => {},
  };

  const { rerender } = render(
    core.wrap(
      <ConversationView
        actions={actions}
        conversationId="cnv_home"
        draftSource={fixedDraftSource("")}
        groupId="grp_home"
        live={true}
        state={baseState}
        surfaceActive={true}
        variant="home"
        workspaceId="wsp_home"
      />
    )
  );

  // Real sessionBrowser binding auto-mounts inline at the Home chat tail.
  const inlineTail = await screen.findByTestId("agent-browser-inline-tail");
  expect(screen.queryByRole("button", { name: "Cloud browser" })).toBeNull();
  expect(document.querySelector("[data-agent-browser-header]")).toBeNull();
  expect(within(inlineTail).queryByRole("button", { name: "Hide browser" })).toBeNull();

  // Pop out moves to floating (which offers Hide browser), and Hide returns to inline tail.
  await userEvent.click(within(inlineTail).getByRole("button", { name: "Pop out" }));
  await waitFor(() =>
    expect(document.querySelector("[data-agent-browser-floating]")).not.toBeNull()
  );
  await userEvent.click(screen.getByRole("button", { name: "Hide browser" }));
  const returnedTail = await screen.findByTestId("agent-browser-inline-tail");
  expect(document.querySelector("[data-agent-browser-floating]")).toBeNull();
  expect(
    within(returnedTail).queryByRole("button", { name: "Hide browser" })
  ).toBeNull();

  // When sync pauses on Home, the top status row appears without adding a Cloud browser button.
  rerender(
    core.wrap(
      <ConversationView
        actions={actions}
        conversationId="cnv_home"
        draftSource={fixedDraftSource("")}
        groupId="grp_home"
        live={true}
        state={{ ...baseState, syncWarning: "stale" }}
        surfaceActive={true}
        variant="home"
        workspaceId="wsp_home"
      />
    )
  );

  const status = await screen.findByTestId("chat-sync-paused");
  expect(status.closest("[data-agent-browser-header]")).not.toBeNull();
  expect(screen.queryByRole("button", { name: "Cloud browser" })).toBeNull();
});

it("re-clamps Home floating browser top offset when sync-paused header mounts and unmounts", async () => {
  const binding = {
    agent_id: "agent-home-float",
    session_id: "session-home-float",
    status: "ready",
    control: "handoff_pending" as const,
    busy: false,
    updated_at: "2026-12-30T00:00:00.000000Z",
  };
  const core = createScriptedCore({
    values: (topic) => {
      if (topic.topic === "sessionBrowser") return { browser: binding };
      if (topic.topic === "browserView") {
        return {
          tabs: [
            {
              tab_id: "tab-1",
              title: "Dashboard",
              url: "https://status.example.com",
            },
          ],
          tab: "tab-1",
          status: "agent",
          controlling: false,
          error: null,
          pending: false,
          frame: null,
        };
      }
      return undefined;
    },
    calls: () => null,
  });

  const rectSpy = vi
    .spyOn(HTMLElement.prototype, "getBoundingClientRect")
    .mockImplementation(function (this: HTMLElement) {
      if (this.hasAttribute("data-agent-browser-header")) {
        return {
          x: 0,
          y: 0,
          top: 0,
          left: 0,
          bottom: 44,
          right: 1000,
          width: 1000,
          height: 44,
          toJSON: () => ({}),
        } as DOMRect;
      }
      return {
        x: 0,
        y: 0,
        top: 0,
        left: 0,
        bottom: 800,
        right: 1000,
        width: 1000,
        height: 800,
        toJSON: () => ({}),
      } as DOMRect;
    });

  try {
    const baseState = {
      activity: undefined,
      assistantDraft: undefined,
      awaitingReply: false,
      awaitingSince: undefined,
      awaitingTimedOut: false,
      connection: "live" as const,
      conversation: {
        id: "cnv_home_float",
        group_id: "grp_home_float",
        kind: "user_chat" as const,
        status: "active" as const,
        title: "Home",
        updated_at: 1,
      },
      draftAttachments: [],
      errorKind: undefined,
      lastBackoffMs: 0,
      messages: [],
      serverMessages: [],
      participantStatus: {
        conversationId: "cnv_home_float",
        participantId: "part_home_float",
        state: "active" as const,
        status: "working",
        updatedAt: 1,
      },
      pending: [],
      status: "ready" as const,
      syncWarning: undefined as "stale" | undefined,
    };
    const actions = {
      discard: () => {},
      refresh: () => {},
      removeAttachment: () => {},
      retry: () => {},
      retryAttachment: () => {},
      send: () => {},
      setDraft: () => {},
    };

    const { rerender } = render(
      core.wrap(
        <ConversationView
          actions={actions}
          conversationId="cnv_home_float"
          draftSource={fixedDraftSource("")}
          groupId="grp_home_float"
          live={true}
          state={baseState}
          surfaceActive={true}
          variant="home"
          workspaceId="wsp_home_float"
        />
      )
    );

    const inlineTail = await screen.findByTestId("agent-browser-inline-tail");
    await userEvent.click(within(inlineTail).getByRole("button", { name: "Pop out" }));
    await waitFor(() =>
      expect(
        document.querySelector<HTMLElement>("[data-agent-browser-floating]")
      ).not.toBeNull()
    );
    const floatingEl = document.querySelector<HTMLElement>(
      "[data-agent-browser-floating]"
    )!;
    expect(floatingEl.style.top).toBe("16px");

    rerender(
      core.wrap(
        <ConversationView
          actions={actions}
          conversationId="cnv_home_float"
          draftSource={fixedDraftSource("")}
          groupId="grp_home_float"
          live={true}
          state={{ ...baseState, syncWarning: "stale" }}
          surfaceActive={true}
          variant="home"
          workspaceId="wsp_home_float"
        />
      )
    );
    await screen.findByTestId("chat-sync-paused");
    await waitFor(() => expect(floatingEl.style.top).toBe("60px"));

    rerender(
      core.wrap(
        <ConversationView
          actions={actions}
          conversationId="cnv_home_float"
          draftSource={fixedDraftSource("")}
          groupId="grp_home_float"
          live={true}
          state={baseState}
          surfaceActive={true}
          variant="home"
          workspaceId="wsp_home_float"
        />
      )
    );
    await waitFor(() => expect(floatingEl.style.top).toBe("16px"));
  } finally {
    rectSpy.mockRestore();
  }
});

it("re-opens cardless handoff_pending inline on Home across surfaceActive false -> true and stops after control returns to agent", async () => {
  let control: "handoff_pending" | "agent" = "handoff_pending";
  const core = createScriptedCore({
    values: (topic) => {
      if (topic.topic === "sessionBrowser") {
        return {
          browser: {
            agent_id: "agent-home-rt",
            session_id: "session-home-rt",
            status: "ready",
            control,
            busy: false,
            updated_at: "2026-12-30T10:00:00.000000Z",
          },
        };
      }
      if (topic.topic === "browserView") {
        return {
          tabs: [
            {
              tab_id: "tab-1",
              title: "Dashboard",
              url: "https://status.example.com",
            },
          ],
          tab: "tab-1",
          status: "waiting",
          controlling: false,
          error: null,
          pending: false,
          frame: null,
        };
      }
      return undefined;
    },
    calls: () => null,
  });

  const baseState = {
    activity: undefined,
    assistantDraft: undefined,
    awaitingReply: false,
    awaitingSince: undefined,
    awaitingTimedOut: false,
    connection: "live" as const,
    conversation: {
      id: "cnv_home_rt",
      group_id: "grp_home_rt",
      kind: "user_chat" as const,
      status: "active" as const,
      title: "Home",
      updated_at: 1,
    },
    draftAttachments: [],
    errorKind: undefined,
    lastBackoffMs: 0,
    messages: [],
    serverMessages: [],
    participantStatus: {
      conversationId: "cnv_home_rt",
      participantId: "part_home_rt",
      state: "active" as const,
      status: "working",
      updatedAt: 1,
    },
    pending: [],
    status: "ready" as const,
    syncWarning: undefined,
  };
  const actions = {
    discard: () => {},
    refresh: () => {},
    removeAttachment: () => {},
    retry: () => {},
    retryAttachment: () => {},
    send: () => {},
    setDraft: () => {},
  };

  const { rerender } = render(
    core.wrap(
      <ConversationView
        actions={actions}
        conversationId="cnv_home_rt"
        draftSource={fixedDraftSource("")}
        groupId="grp_home_rt"
        live={true}
        state={baseState}
        surfaceActive={true}
        variant="home"
        workspaceId="wsp_home_rt"
      />
    )
  );

  // First visit to Home auto-mounts exactly one inline browser tail.
  await screen.findByTestId("agent-browser-inline-tail");
  expect(screen.getAllByTestId("agent-browser-inline-tail")).toHaveLength(1);

  // Leaving Home (surfaceActive=false) unmounts the inline tail.
  rerender(
    core.wrap(
      <ConversationView
        actions={actions}
        conversationId="cnv_home_rt"
        draftSource={fixedDraftSource("")}
        groupId="grp_home_rt"
        live={true}
        state={baseState}
        surfaceActive={false}
        variant="home"
        workspaceId="wsp_home_rt"
      />
    )
  );
  await waitFor(() =>
    expect(screen.queryByTestId("agent-browser-inline-tail")).toBeNull()
  );

  // Returning to Home (surfaceActive=true) while still handoff_pending restores exactly one inline tail.
  rerender(
    core.wrap(
      <ConversationView
        actions={actions}
        conversationId="cnv_home_rt"
        draftSource={fixedDraftSource("")}
        groupId="grp_home_rt"
        live={true}
        state={baseState}
        surfaceActive={true}
        variant="home"
        workspaceId="wsp_home_rt"
      />
    )
  );
  await screen.findByTestId("agent-browser-inline-tail");
  expect(screen.getAllByTestId("agent-browser-inline-tail")).toHaveLength(1);

  // Once control returns to "agent", leaving and returning to Home must not re-open it.
  control = "agent";
  await act(async () => {
    core.changed("sessionBrowser");
    await Promise.resolve();
  });
  rerender(
    core.wrap(
      <ConversationView
        actions={actions}
        conversationId="cnv_home_rt"
        draftSource={fixedDraftSource("")}
        groupId="grp_home_rt"
        live={true}
        state={baseState}
        surfaceActive={false}
        variant="home"
        workspaceId="wsp_home_rt"
      />
    )
  );
  await waitFor(() =>
    expect(screen.queryByTestId("agent-browser-inline-tail")).toBeNull()
  );
  rerender(
    core.wrap(
      <ConversationView
        actions={actions}
        conversationId="cnv_home_rt"
        draftSource={fixedDraftSource("")}
        groupId="grp_home_rt"
        live={true}
        state={baseState}
        surfaceActive={true}
        variant="home"
        workspaceId="wsp_home_rt"
      />
    )
  );
  expect(screen.queryByTestId("agent-browser-inline-tail")).toBeNull();
});
