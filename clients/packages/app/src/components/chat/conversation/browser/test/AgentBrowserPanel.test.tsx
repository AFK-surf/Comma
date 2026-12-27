import { render, screen, waitFor, fireEvent, act } from "@comma/test-utils/render";
import userEvent from "@testing-library/user-event";
import { it, expect } from "vitest";
import { renderHook, within } from "@testing-library/react";
import { AgentBrowserPanel } from "../AgentBrowserPanel";
import { placeWindow } from "../FloatingAgentBrowser";
import { useSessionBrowser } from "../useSessionBrowser";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import type { ReactNode } from "react";

const frame = (seq: number) => ({ seq, data: "", width: 1280, height: 720 });

const text = () =>
  screen.queryByRole("textbox", { name: "Text to type in the browser" });

it("offers text input only under takeover and stops its stream when unmounted", async () => {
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
    tabs: [{ tab_id: "tab", title: "Test page", url: "https://example.com" }],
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
    calls: (name) => (name === "browserView.command" ? { closed: false } : null),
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
  act(() => {
    view = { ...view, controlling: true, status: "human" };
    core.changed("browserView");
  });
  await waitFor(() => expect(text()).toBeEnabled());
  fireEvent.change(text()!, { target: { value: "中文輸入" } });
  await userEvent.click(screen.getByRole("button", { name: "Send text" }));
  await waitFor(() =>
    expect(core.sentTo("browserView.input")).toEqual([
      expect.objectContaining({
        viewer: taken!.viewer,
        input: { type: "text", text: "中文輸入" },
      }),
    ])
  );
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
    frame: frame(1),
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
  // A browser on no page yet says so instead of a blank screen.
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
