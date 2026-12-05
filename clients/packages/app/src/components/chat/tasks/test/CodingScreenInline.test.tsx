// The sandbox's screen in the conversation: the Task's owner alone has it, it floats in a look-only ScreenStreamWindow
// docked inside the conversation pane, holds a view only while the page is visible, can be dismissed, and leaves the
// picture to the side panel while the screen has a tab there.
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { flush } from "@comma/test-utils/fake-clock";
import { cleanup, render, screen } from "@comma/test-utils/render";
import { stubProperty } from "@comma/test-utils/stub-property";
import userEvent from "@testing-library/user-event";
import { act } from "react";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import {
  screenPageId,
  useOptionalChatSidebar,
} from "../../../chat-sidebar/ChatSidebarContext";
import { useDeviceScreenSource } from "../../../remote-screen/useDeviceScreenSource";
import { CodingScreenInline } from "../CodingScreenInline";

const windowed = vi.hoisted(() => ({ props: [] as Record<string, unknown>[] }));
vi.mock("../../../chat-sidebar/ChatSidebarContext", async (original) => ({
  ...(await original<typeof import("../../../chat-sidebar/ChatSidebarContext")>()),
  useOptionalChatSidebar: vi.fn(),
}));
vi.mock("../../../remote-screen/useDeviceScreenSource", () => ({
  useDeviceScreenSource: vi.fn(() => ({ key: "source" })),
}));
vi.mock("../../../remote-screen/ScreenStreamWindow", () => ({
  ScreenStreamWindow: (props: Record<string, unknown>) => {
    windowed.props.push(props);
    const onExpand = props.onExpand as (() => void) | undefined;
    const onClose = props.onClose as (() => void) | undefined;
    return (
      <div data-testid="sandbox-screen-window">
        {onExpand ? (
          <button onClick={onExpand} type="button">
            Open in side panel
          </button>
        ) : null}
        {onClose ? (
          <button onClick={onClose} type="button">
            Close
          </button>
        ) : null}
      </div>
    );
  },
}));

const OWNER = "usr_ada";
const DEVICE = "dev-sbx-cnv_1";
const host = { workspaceId: "w1", groupId: "grp_1", conversationId: "cnv_1" };
const openScreen = vi.fn();
const user = () => userEvent.setup({ advanceTimers: vi.advanceTimersByTime });
let visibility: DocumentVisibilityState = "visible";
let fullscreenElement: Element | null = null;

function setVisibility(next: DocumentVisibilityState) {
  visibility = next;
  act(() => {
    document.dispatchEvent(new Event("visibilitychange"));
  });
}

function setFullscreen(next: Element | null) {
  fullscreenElement = next;
  act(() => {
    document.dispatchEvent(new Event("fullscreenchange"));
  });
}

async function mountScreen(viewer = OWNER, containment?: HTMLElement | null) {
  const sent: string[] = [];
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "session"
        ? { phase: "signed_in", userId: viewer, audience: "comma", sessionId: "s1" }
        : undefined,
    calls: (name) => {
      sent.push(name);
      return null;
    },
  });
  render(
    core.wrap(
      <CodingScreenInline
        coding={{ workspaceId: "w1", taskId: "cnv_1" }}
        containment={containment}
        device={DEVICE}
        groupId="grp_1"
        owner={OWNER}
      />
    )
  );
  await flush();
  return sent;
}

beforeEach(() => {
  visibility = "visible";
  fullscreenElement = null;
  vi.spyOn(document, "visibilityState", "get").mockImplementation(() => visibility);
  stubProperty(document, "fullscreenElement", { get: () => fullscreenElement });
  windowed.props = [];
  openScreen.mockClear();
  vi.mocked(useDeviceScreenSource).mockClear();
  vi.mocked(useOptionalChatSidebar).mockReturnValue({
    activeHost: host,
    isOpen: false,
    openScreen,
  } as never);
});
afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
});

it("shows the Task's owner the sandbox's display live in a look-only floating window docked to the chat pane", async () => {
  const pane = document.createElement("div");
  const sent = await mountScreen(OWNER, pane);
  expect(screen.getByTestId("sandbox-screen-window")).toBeTruthy();
  expect(windowed.props.at(-1)).toMatchObject({
    looks: true,
    hideName: true,
    initialTarget: "display",
    deviceName: "Sandbox screen, live",
    containment: pane,
  });
  expect(vi.mocked(useDeviceScreenSource)).toHaveBeenLastCalledWith(
    "w1",
    DEVICE,
    [],
    undefined,
    "cnv_1"
  );
  expect(sent).not.toContain("coding.screen");

  await user().click(screen.getByRole("button", { name: "Open in side panel" }));
  expect(openScreen).toHaveBeenCalledWith(host, {
    workspaceId: "w1",
    device: DEVICE,
    apps: [],
    target: "display",
    task: "cnv_1",
  });

  await user().click(screen.getByRole("button", { name: "Close" }));
  expect(screen.queryByTestId("sandbox-screen-window")).toBeNull();
});

it("shows nothing to another member", async () => {
  await mountScreen("usr_bo");
  expect(screen.queryByTestId("sandbox-screen-window")).toBeNull();
  expect(vi.mocked(useDeviceScreenSource)).not.toHaveBeenCalled();
});

it("holds no view while the page is hidden", async () => {
  visibility = "hidden";
  fullscreenElement = document.createElement("div");
  await mountScreen();
  expect(screen.queryByTestId("sandbox-screen-window")).toBeNull();
  expect(vi.mocked(useDeviceScreenSource)).not.toHaveBeenCalled();
});

it("keeps the floating screen mounted when the page turns hidden while fullscreen, then releases once hidden and out of fullscreen", async () => {
  await mountScreen();
  const card = screen.getByTestId("sandbox-screen-window");
  setFullscreen(card);
  setVisibility("hidden");

  await act(async () => {
    vi.advanceTimersByTime(10_000);
  });
  expect(screen.getByTestId("sandbox-screen-window")).toBe(card);

  setFullscreen(null);
  expect(screen.getByTestId("sandbox-screen-window")).toBe(card);

  await act(async () => {
    vi.advanceTimersByTime(1_500);
  });
  expect(screen.queryByTestId("sandbox-screen-window")).toBeNull();
});

it("survives brief occlusion flickers (such as Space transitions) and releases when the page stays hidden", async () => {
  await mountScreen();
  const card = screen.getByTestId("sandbox-screen-window");

  setVisibility("hidden");
  await act(async () => {
    vi.advanceTimersByTime(600);
  });
  expect(screen.getByTestId("sandbox-screen-window")).toBe(card);

  setVisibility("visible");
  await act(async () => {
    vi.advanceTimersByTime(2_000);
  });
  expect(screen.getByTestId("sandbox-screen-window")).toBe(card);

  setVisibility("hidden");
  await act(async () => {
    vi.advanceTimersByTime(1_500);
  });
  expect(screen.queryByTestId("sandbox-screen-window")).toBeNull();

  setVisibility("visible");
  expect(screen.getByTestId("sandbox-screen-window")).toBeTruthy();
});

it("does not unmount if visibilitychange hidden arrives just before fullscreenchange", async () => {
  await mountScreen();
  const card = screen.getByTestId("sandbox-screen-window");

  setVisibility("hidden");
  await act(async () => {
    vi.advanceTimersByTime(50);
  });
  setFullscreen(card);
  await act(async () => {
    vi.advanceTimersByTime(5_000);
  });
  expect(screen.getByTestId("sandbox-screen-window")).toBe(card);
});

it("leaves the picture to the side panel while the screen has a tab there", async () => {
  const page = { device: DEVICE, apps: [], target: "display" as const };
  vi.mocked(useOptionalChatSidebar).mockReturnValue({
    activeHost: host,
    isOpen: true,
    activeSession: { screenPages: [{ ...page, id: screenPageId(page) }] },
    openScreen,
  } as never);
  await mountScreen();
  expect(screen.queryByTestId("sandbox-screen-window")).toBeNull();
});
