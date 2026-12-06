import "@comma/ui/styles.css";
import "@comma/app/styles.css";
import type { ListedScreen } from "@comma/core-client";
import type { ScreenViewEvent } from "@comma/core/contract";
import { act, cleanup, render, screen } from "@comma/test-utils/render";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import { userEvent } from "vitest/browser";
import {
  ChatSidebarProvider,
  screenPageId,
  useChatSidebar,
  useRegisterChatSidebarHost,
  type ChatSidebarContextValue,
  type ChatSidebarHost,
  type ChatSidebarScreenPage,
} from "../../chat-sidebar/ChatSidebarContext";
import { DeviceScreenPanel } from "../DeviceScreenPanel";
import { ScreenWindowHost } from "../ScreenWindowHost";
import type { ScreenViewMessage } from "../meshScreenStream";
import type { ScreenStreamSource } from "../ScreenStreamStage";
import { closeScreenWindows } from "../screenWindows";
import { fakeDeviceCapabilities, fakePhone } from "./fakeScreenDevice";

type SentWakeup = {
  workspaceId: string;
  groupId: string;
  conversationId: string;
  text: string;
  consumeDraft?: boolean | undefined;
};

const sentWakeups: SentWakeup[] = [];
let onWakeupSent: ((conversationId: string) => void) | undefined;

vi.mock("../../chat/ChatProvider", async (actual) => {
  const registry = {
    beginAttempt: () => ({
      signal: new AbortController().signal,
      isCurrent: () => true,
      release: () => undefined,
      retain: (workspaceId: string, groupId: string, conversationId: string) => ({
        channel: {
          send: async (text: string, options?: { consumeDraft?: boolean }) => {
            onWakeupSent?.(conversationId);
            sentWakeups.push({
              workspaceId,
              groupId,
              conversationId,
              text,
              consumeDraft: options?.consumeDraft,
            });
          },
        },
        release: () => undefined,
      }),
      run: <T,>(operation: (signal: AbortSignal) => PromiseLike<T> | T) =>
        Promise.resolve(operation(new AbortController().signal)),
    }),
    getHomeConversationTarget: () => undefined,
  };
  return {
    ...(await actual<typeof import("../../chat/ChatProvider")>()),
    useOptionalChatRegistry: () => registry,
  };
});

let currentSource: ScreenStreamSource;
vi.mock("../useDeviceScreenSource", () => ({
  useDeviceScreenSource: () => currentSource,
}));

const SIM: ListedScreen = {
  id: "simulator:A119A827-41D5-49E0-9689-710DB19BF30E",
  instance: "i1",
  name: "iPhone 17",
  title: "iPhone 17 · iOS 27.0",
  width: 1206,
  height: 2622,
  peek: true,
  capabilities: { input: "touch", buttons: [], panels: [] },
};

const OWNER_HOST: ChatSidebarHost = {
  workspaceId: "workspace",
  groupId: "group",
  conversationId: "chat-owner",
};

const OTHER_HOST: ChatSidebarHost = {
  workspaceId: "workspace",
  groupId: "group",
  conversationId: "chat-other",
};

async function untilPage(what: () => boolean, root: Document = document) {
  while (!what())
    await new Promise<void>((resolve) => {
      const seen = new MutationObserver(() => {
        seen.disconnect();
        resolve();
      });
      seen.observe(root.body, {
        attributes: true,
        childList: true,
        subtree: true,
        characterData: true,
      });
    });
}

let sourceSeq = 0;

function makeStation(
  capabilities?: ScreenStreamSource["capabilities"],
  options?: { deferOpen?: boolean }
) {
  let emit: ((event: ScreenViewEvent) => void) | undefined;
  let lastView = 0;
  const opened: Array<{ view: number; target?: string; control: boolean }> = [];
  const switched: Array<{ view: number; control: boolean }> = [];
  const timeline: string[] = [];
  const pendingConfirms: Array<() => void> = [];
  const source: ScreenStreamSource = {
    key: `workspace\ndevice\ntakeover-${++sourceSeq}`,
    ...(capabilities ? { capabilities } : {}),
    view: {
      open: (request, onEvent, signal) =>
        new Promise((_, no) => {
          signal.addEventListener("abort", () =>
            no(Object.assign(new Error("cancelled"), { code: "cancelled" }))
          );
          emit = onEvent;
          lastView += 1;
          const viewId = lastView;
          const reqControl = request.control === true;
          opened.push({
            view: viewId,
            target: request.target,
            control: reqControl,
          });
          timeline.push(`open:${viewId}:${request.target ?? "default"}:${reqControl}`);
          const confirm = () => {
            timeline.push(`confirm:${viewId}:${reqControl}`);
            onEvent({ type: "open", view: viewId });
            onEvent({
              type: "state",
              state: { control: reqControl, switches: true },
            });
          };
          if (options?.deferOpen) pendingConfirms.push(confirm);
          else queueMicrotask(confirm);
        }),
      send: (view: number, message: ScreenViewMessage) => {
        if (!("control" in message)) return;
        switched.push({ view, control: message.control });
        timeline.push(`switch:${view}:${message.control}`);
        emit?.({ type: "state", state: { control: message.control } });
      },
    },
  };
  return {
    source,
    opened,
    switched,
    timeline,
    confirmNextOpen: () => {
      const next = pendingConfirms.shift();
      if (next) act(() => next());
    },
    says: (state: Extract<ScreenViewEvent, { type: "state" }>["state"]) =>
      act(() => emit?.({ type: "state", state })),
  };
}

function SidebarBridge({
  host,
  onSidebar,
}: {
  host: ChatSidebarHost;
  onSidebar(sidebar: ChatSidebarContextValue): void;
}) {
  useRegisterChatSidebarHost(host);
  onSidebar(useChatSidebar());
  return null;
}

beforeEach(() => {
  sentWakeups.length = 0;
});

afterEach(() => {
  closeScreenWindows();
  cleanup();
});

it("shows the 40px dot-free agent control bar on desktop, latches human takeover across target swaps & lease expiry, and wakes the owning chat on Return to agent", async () => {
  const desktop = makeStation();
  currentSource = desktop.source;
  const target = {
    workspaceId: "workspace",
    device: "mac",
    apps: ["Notes"],
    host: OWNER_HOST,
  };
  const page: ChatSidebarScreenPage = { ...target, id: screenPageId(target) };

  render(
    createScriptedCore({ values: () => undefined }).wrap(
      <ChatSidebarProvider>
        <div style={{ display: "flex", width: 440, height: 640 }}>
          <DeviceScreenPanel active page={page} />
        </div>
      </ChatSidebarProvider>
    )
  );

  await untilPage(() => desktop.timeline.includes("confirm:1:false"));
  // Idle desktop shows top-bar Watch / Control segments and NO agent control bar.
  expect(screen.getByRole("button", { name: "Watch" })).toBeInTheDocument();
  expect(screen.getByRole("button", { name: "Control" })).toBeInTheDocument();
  expect(screen.queryByTestId("remote-screen-agent-control-toolbar")).toBeNull();

  // Desktop Computer Use starts: 40px bar appears (`Agent controlling` + `Take control`), redundant Watch/Control hidden.
  desktop.says({ agent: true });
  await untilPage(
    () => screen.queryByTestId("remote-screen-agent-control-toolbar") !== null
  );
  const bar = screen.getByTestId("remote-screen-agent-control-toolbar");
  expect(bar).toHaveAttribute("data-agent-control", "agent");
  expect(bar.getBoundingClientRect().height).toBe(40);
  expect(screen.queryByRole("button", { name: "Watch" })).toBeNull();
  expect(screen.queryByRole("button", { name: "Control" })).toBeNull();

  // User clicks Take control -> sends `{ control: true }` and switches bar to `You're in control` + `Return to agent`.
  await userEvent.click(screen.getByRole("button", { name: "Take control" }));
  await untilPage(() => bar.getAttribute("data-agent-control") === "human");
  expect(desktop.switched).toEqual([{ view: 1, control: true }]);

  // Empty app (`windows: 0`), switching `app <-> display`, and `agent: false` lease expiry MUST keep human takeover latched.
  desktop.says({ windows: 0 });
  await act(async () => undefined);
  expect(bar).toHaveAttribute("data-agent-control", "human");
  expect(desktop.switched).toEqual([{ view: 1, control: true }]);

  await userEvent.click(screen.getByRole("button", { name: "Desktop" }));
  await untilPage(() => desktop.opened.length === 2);
  expect(desktop.opened[1]).toEqual({ view: 2, target: "display", control: true });

  desktop.says({ agent: false });
  await act(async () => undefined);
  expect(screen.getByTestId("remote-screen-agent-control-toolbar")).toHaveAttribute(
    "data-agent-control",
    "human"
  );
  expect(screen.getByRole("button", { name: "Return to agent" })).toBeInTheDocument();

  // Return to agent releases Control (`{ control: false }`), clears takeover bar, and wakes OWNER_HOST with `get_app_state`.
  await userEvent.click(screen.getByRole("button", { name: "Return to agent" }));
  await untilPage(() => sentWakeups.length === 1);
  // Make-before-break: old app view (view 1) does NOT release Control until Station confirms display view (view 2) is in Control.
  expect(desktop.timeline).toEqual([
    "open:1:app:false",
    "confirm:1:false",
    "switch:1:true",
    "open:2:display:true",
    "confirm:2:true",
    "switch:1:false",
    "switch:2:false",
  ]);
  expect(screen.queryByTestId("remote-screen-agent-control-toolbar")).toBeNull();
  expect(sentWakeups[0]).toMatchObject({
    workspaceId: OWNER_HOST.workspaceId,
    groupId: OWNER_HOST.groupId,
    conversationId: OWNER_HOST.conversationId,
    consumeDraft: false,
  });
  expect(sentWakeups[0]!.text).toContain("get_app_state");
});

it("keeps explicit desktop Control when an agent starts, preserves takeover in a pop-out window, and routes Return to the owning chat after switching active chats", async () => {
  const desktop = makeStation();
  currentSource = desktop.source;
  const open = vi.spyOn(window, "open");
  let sidebar: ChatSidebarContextValue | undefined;
  const target = {
    workspaceId: "workspace",
    device: "mac",
    apps: ["Safari"],
    host: OWNER_HOST,
  };
  const page: ChatSidebarScreenPage = { ...target, id: screenPageId(target) };

  const core = createScriptedCore({ values: () => undefined });
  const renderTree = (activeHost: ChatSidebarHost) =>
    core.wrap(
      <ChatSidebarProvider>
        <SidebarBridge host={activeHost} onSidebar={(value) => (sidebar = value)} />
        <div style={{ display: "flex", width: 440, height: 640 }}>
          <DeviceScreenPanel active page={page} />
        </div>
        <ScreenWindowHost />
      </ChatSidebarProvider>
    );
  const view = render(renderTree(OWNER_HOST));

  await untilPage(() => desktop.timeline.includes("confirm:1:false"));
  // User is already driving desktop before Computer Use starts.
  await userEvent.click(screen.getByRole("button", { name: "Control" }));
  expect(desktop.switched).toEqual([{ view: 1, control: true }]);

  // Agent starts while user already drives: MUST NOT steal Control back to Watch, and latches `human` bar.
  desktop.says({ agent: true });
  await untilPage(
    () =>
      screen
        .queryByTestId("remote-screen-agent-control-toolbar")
        ?.getAttribute("data-agent-control") === "human"
  );
  expect(desktop.switched).toEqual([{ view: 1, control: true }]);

  // Agent lease expires, then user pops screen out to its own window and switches main sidebar to OTHER_HOST.
  desktop.says({ agent: false });
  await act(async () => undefined);
  await userEvent.click(screen.getByRole("button", { name: "Open in window" }));
  const child = open.mock.results.at(-1)!.value as Window;
  await untilPage(
    () =>
      child.document
        .querySelector('[data-testid="remote-screen-agent-control-toolbar"]')
        ?.getAttribute("data-agent-control") === "human",
    child.document
  );
  // Pop-out handoff MUST NOT dip Control to `false` on the wire before the pop-out window attaches.
  expect(desktop.switched).toEqual([{ view: 1, control: true }]);
  // Switch the main window's active sidebar chat to OTHER_HOST while the pop-out window stays open.
  view.rerender(renderTree(OTHER_HOST));
  await untilPage(
    () => sidebar?.activeHost?.conversationId === OTHER_HOST.conversationId
  );

  // Clicking Return to agent inside the pop-out window MUST flush `{ control: false }` BEFORE waking OWNER_HOST.
  onWakeupSent = (conversationId) => desktop.timeline.push(`wakeup:${conversationId}`);
  const returnButton = [
    ...child.document.querySelectorAll<HTMLButtonElement>("button"),
  ].find((button) => button.textContent?.includes("Return to agent"))!;
  returnButton.click();
  await untilPage(() => sentWakeups.length === 1, child.document);
  onWakeupSent = undefined;
  expect(sentWakeups[0]!.conversationId).toBe(OWNER_HOST.conversationId);
  expect(sentWakeups[0]!.text).toContain("get_app_state");
  const releaseIndex = desktop.timeline.indexOf("switch:1:false");
  const wakeupIndex = desktop.timeline.indexOf(`wakeup:${OWNER_HOST.conversationId}`);
  expect(releaseIndex).toBeGreaterThan(-1);
  expect(wakeupIndex).toBeGreaterThan(releaseIndex);
});

it("keeps simulator stage Watch/Control capsule intact and wakes the owning chat with observe when switching Control back to Watch during an agent lease", async () => {
  const sim = makeStation(fakeDeviceCapabilities(fakePhone));
  currentSource = sim.source;
  const target = {
    workspaceId: "workspace",
    device: "mac",
    apps: [],
    screen: SIM,
    host: OWNER_HOST,
  };
  const page: ChatSidebarScreenPage = { ...target, id: screenPageId(target) };

  render(
    createScriptedCore({
      values: () => undefined,
      calls: (name) =>
        name === "devices.listScreens"
          ? { screens: [SIM], avds: [], simulators: [] }
          : {},
    }).wrap(
      <ChatSidebarProvider>
        <div style={{ display: "flex", width: 640, height: 720 }}>
          <DeviceScreenPanel active page={page} />
        </div>
      </ChatSidebarProvider>
    )
  );

  await untilPage(() => sim.timeline.includes("confirm:1:false"));
  sim.says({ agent: true });
  await untilPage(
    () =>
      screen.getByTestId("remote-screen-choice").getAttribute("data-shown") === "true"
  );
  // Simulator uses its stage capsule (`remote-screen-choice`), never the desktop bar.
  expect(screen.queryByTestId("remote-screen-agent-control-toolbar")).toBeNull();

  await userEvent.click(screen.getByRole("button", { name: "Control" }));
  await untilPage(
    () =>
      screen.getByRole("button", { name: "Control" }).getAttribute("aria-pressed") ===
      "true"
  );
  await userEvent.click(screen.getByRole("button", { name: "Watch" }));
  await untilPage(() => sentWakeups.length === 1);
  expect(sentWakeups[0]!.conversationId).toBe(OWNER_HOST.conversationId);
  expect(sentWakeups[0]!.text).toContain("observe");
});

it("keeps Control unbroken when opened from display with apps: [] and swapped display -> app over an async mesh open", async () => {
  const desktop = makeStation(undefined, { deferOpen: true });
  currentSource = desktop.source;
  const target = {
    workspaceId: "workspace",
    device: "mac",
    apps: [],
    target: "display" as const,
    host: OWNER_HOST,
  };
  const page: ChatSidebarScreenPage = { ...target, id: screenPageId(target) };

  render(
    createScriptedCore({ values: () => undefined }).wrap(
      <ChatSidebarProvider>
        <div style={{ display: "flex", width: 440, height: 640 }}>
          <DeviceScreenPanel active page={page} />
        </div>
      </ChatSidebarProvider>
    )
  );

  await untilPage(() => desktop.opened.length === 1);
  desktop.confirmNextOpen();
  desktop.says({ agent: true });
  await untilPage(
    () => screen.queryByTestId("remote-screen-agent-control-toolbar") !== null
  );

  // Take control on display, then toggle display -> app (with appName === undefined).
  await userEvent.click(screen.getByRole("button", { name: "Take control" }));
  await untilPage(
    () =>
      screen
        .getByTestId("remote-screen-agent-control-toolbar")
        .getAttribute("data-agent-control") === "human"
  );

  await userEvent.click(screen.getByRole("button", { name: "Desktop" }));
  await untilPage(() => desktop.opened.length === 2);

  // While view 2 (`app`) is still opening over the mesh, view 1 (`display`) MUST NOT release Control yet!
  expect(desktop.opened[1]).toEqual({ view: 2, target: "app", control: true });
  expect(desktop.timeline).toEqual([
    "open:1:display:false",
    "confirm:1:false",
    "switch:1:true",
    "open:2:app:true",
  ]);

  // Only once Station confirms view 2 (`app`, `control: true`) does view 1 release Control.
  desktop.confirmNextOpen();
  await Promise.resolve();
  expect(desktop.timeline).toEqual([
    "open:1:display:false",
    "confirm:1:false",
    "switch:1:true",
    "open:2:app:true",
    "confirm:2:true",
    "switch:1:false",
  ]);
});

it("clears latched takeover when hiding the tab (active=false) or when the Mac locks (loginwindow)", async () => {
  const desktop = makeStation();
  currentSource = desktop.source;
  const target = {
    workspaceId: "workspace",
    device: "mac",
    apps: ["Safari"],
    host: OWNER_HOST,
  };
  const page: ChatSidebarScreenPage = { ...target, id: screenPageId(target) };
  const core = createScriptedCore({ values: () => undefined });
  const renderWithActive = (active: boolean) =>
    core.wrap(
      <ChatSidebarProvider>
        <div style={{ display: "flex", width: 440, height: 640 }}>
          <DeviceScreenPanel active={active} page={page} />
        </div>
      </ChatSidebarProvider>
    );

  const view = render(renderWithActive(true));
  await untilPage(() => desktop.timeline.includes("confirm:1:false"));
  desktop.says({ agent: true });
  await untilPage(
    () => screen.queryByTestId("remote-screen-agent-control-toolbar") !== null
  );
  await userEvent.click(screen.getByRole("button", { name: "Take control" }));
  await untilPage(
    () =>
      screen
        .getByTestId("remote-screen-agent-control-toolbar")
        .getAttribute("data-agent-control") === "human"
  );

  // 1) Mac screen locks (`loginwindow`) during human takeover: drops BOTH Control and humanTakeover.
  desktop.says({ apps: ["loginwindow"], windows: 1 });
  await untilPage(
    () =>
      screen
        .getByTestId("remote-screen-agent-control-toolbar")
        .getAttribute("data-agent-control") === "agent"
  );
  expect(desktop.switched.at(-1)).toEqual({ view: 1, control: false });

  // Unlock and re-take Control, then hide the tab (`active = false`) while the agent finishes.
  desktop.says({ apps: ["Safari"], windows: 1 });
  await untilPage(
    () => !screen.getByRole("button", { name: "Take control" }).hasAttribute("disabled")
  );
  await userEvent.click(screen.getByRole("button", { name: "Take control" }));
  await untilPage(
    () =>
      screen
        .getByTestId("remote-screen-agent-control-toolbar")
        .getAttribute("data-agent-control") === "human"
  );

  view.rerender(renderWithActive(false));
  await act(async () => {
    await Promise.resolve();
  });
  expect(desktop.switched.at(-1)).toEqual({ view: 1, control: false });

  // Returning to the tab after the agent ended MUST NOT show a ghost "Return to agent" bar or silently grab Control.
  view.rerender(renderWithActive(true));
  await act(async () => {
    await Promise.resolve();
  });
  expect(screen.queryByTestId("remote-screen-agent-control-toolbar")).toBeNull();
  expect(
    screen.getByRole("button", { name: "Watch" }).getAttribute("aria-pressed")
  ).toBe("true");
});
