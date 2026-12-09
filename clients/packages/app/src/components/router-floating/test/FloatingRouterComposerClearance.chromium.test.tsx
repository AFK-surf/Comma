import "@comma/ui/styles.css";
import "@comma/app/styles.css";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { cleanup, render } from "@comma/test-utils/render";
import { AiInput } from "@comma/ui/components/ai-input";
import { useState, type ReactNode } from "react";
import { afterEach, describe, expect, it } from "vitest";
import { page, userEvent } from "vitest/browser";
import { CommaCenterStatusProvider } from "../../sidebar/CommaCenterStatusContext";
import { FloatingRouterChatHost } from "../FloatingRouterChat";
import { RouterChatFloatingProvider } from "../RouterChatFloatingContext";

afterEach(cleanup);

function ComposerProbe({
  onSubmitted,
  placeholder = "Message",
  sendLabel = "Send message",
}: {
  onSubmitted?: (value: string) => void;
  placeholder?: string;
  sendLabel?: string;
}) {
  const [value, setValue] = useState("ship it");
  return (
    <div className="comma-chat-composer-shell">
      <AiInput
        className="comma-chat-composer"
        onAttachPress={() => undefined}
        onSubmit={(submitted) => {
          onSubmitted?.(submitted);
          setValue("");
        }}
        onValueChange={setValue}
        placeholder={placeholder}
        sendLabel={sendLabel}
        showAttachButton
        showVoiceButton
        size="small"
        value={value}
      />
    </div>
  );
}

function ChatSurface({
  onSubmitted,
  sendLabel,
  testId,
  variant = "route",
}: {
  onSubmitted?: (value: string) => void;
  sendLabel?: string;
  testId: string;
  variant?: "route" | "rail" | "home";
}) {
  return (
    <section
      className="comma-chat-route flex min-h-0 w-full min-w-0 flex-1 flex-col bg-main-panel-bg"
      data-testid={testId}
      data-variant={variant}
    >
      <div
        className="comma-chat-body"
        data-panel-open="false"
        data-panel-overlay="true"
      >
        <div className="comma-chat-main">
          <div className="comma-chat-drop-zone">
            <div className="comma-chat-thread-zone">
              <div className="comma-chat-thread">
                <div className="comma-chat-column" data-testid={`${testId}-column`}>
                  <div
                    className="rounded-2xl bg-secondary px-lg py-md text-sm text-primary"
                    data-testid={`${testId}-message`}
                  >
                    Sandbox keepalive was released.
                  </div>
                </div>
              </div>
            </div>
            <div className="comma-chat-composer-zone">
              <div
                className="comma-chat-composer-frame"
                data-testid={`${testId}-composer-frame`}
              >
                <ComposerProbe
                  {...(onSubmitted ? { onSubmitted } : {})}
                  {...(sendLabel ? { sendLabel } : {})}
                />
              </div>
            </div>
          </div>
        </div>
      </div>
    </section>
  );
}

function ShellHarness({
  chatSidebarOpen = false,
  children,
  sidebar,
}: {
  chatSidebarOpen?: boolean;
  children: ReactNode;
  sidebar?: ReactNode;
}) {
  const core = createScriptedCore({ values: () => undefined });
  return core.wrap(
    <CommaCenterStatusProvider>
      <RouterChatFloatingProvider enabled>
        <div className="flex h-screen w-screen overflow-hidden">
          <section
            className="comma-content comma-content-split relative flex min-h-0 min-w-0 flex-1"
            data-chat-sidebar-open={chatSidebarOpen ? "true" : "false"}
          >
            <div
              className="comma-route-outlet relative flex min-h-0 min-w-0 flex-1 overflow-clip bg-main-panel-bg"
              data-floating-router="true"
              data-testid="comma-route-outlet"
            >
              <div className="relative z-[1] flex min-h-0 min-w-0 flex-1">
                {children}
              </div>
              <FloatingRouterChatHost />
            </div>
            {sidebar}
          </section>
        </div>
      </RouterChatFloatingProvider>
    </CommaCenterStatusProvider>
  );
}

function expectSendClearsFab(routeTestId: string, sendLabel = "Send message") {
  const route = document.querySelector<HTMLElement>(`[data-testid="${routeTestId}"]`)!;
  const composer = route.querySelector<HTMLElement>(".comma-chat-composer")!;
  const sendButton = route.querySelector<HTMLButtonElement>(
    `button[aria-label="${sendLabel}"]`
  )!;
  const fab = document.querySelector<HTMLElement>(
    '[data-testid="floating-router-button"]'
  )!;

  const composerRect = composer.getBoundingClientRect();
  const sendRect = sendButton.getBoundingClientRect();
  const fabRect = fab.getBoundingClientRect();

  // At least 12px breathing room between the composer's trailing edge and the FAB.
  expect(fabRect.left - composerRect.right).toBeGreaterThanOrEqual(11);
  expect(fabRect.left - sendRect.right).toBeGreaterThanOrEqual(11);

  // Hit-test the exact center of the Send button to ensure the FAB never intercepts clicks.
  const hit = document.elementFromPoint(
    sendRect.left + sendRect.width / 2,
    sendRect.top + sendRect.height / 2
  );
  expect(hit).not.toBeNull();
  expect(sendButton.contains(hit)).toBe(true);
  expect(fab.contains(hit)).toBe(false);

  return { composerRect, fabRect, route, sendButton, sendRect };
}

describe("Floating Router FAB composer clearance", () => {
  it("keeps the Tasks split-pane Send button clear of the FAB and clickable with the Right Sidebar closed", async () => {
    await page.viewport(960, 640);
    const submitted: string[] = [];

    render(
      <ShellHarness chatSidebarOpen={false}>
        <div className="flex size-full min-h-0 min-w-0" data-slot="task-inbox-view">
          <div
            className="shrink-0 bg-main-panel-bg shadow-[inset_-0.5px_0_0_0_var(--color-border-primary)]"
            data-slot="task-inbox-rail"
            style={{ flexBasis: 312, width: 312 }}
          />
          <div
            className="flex min-h-0 min-w-0 flex-1 flex-col bg-main-panel-bg"
            data-slot="task-inbox-detail"
          >
            <div className="flex min-h-0 min-w-0 flex-1 flex-col [&_.comma-chat-column]:max-w-none [&_.comma-chat-composer-frame]:max-w-none">
              <ChatSurface
                onSubmitted={(text) => submitted.push(text)}
                testId="tasks-inbox-chat"
              />
            </div>
          </div>
        </div>
      </ShellHarness>
    );

    const { composerRect, sendButton } = expectSendClearsFab("tasks-inbox-chat");
    const messageRect = document
      .querySelector<HTMLElement>('[data-testid="tasks-inbox-chat-message"]')!
      .getBoundingClientRect();
    expect(Math.abs(composerRect.left - messageRect.left)).toBeLessThanOrEqual(1);

    await userEvent.click(sendButton);
    expect(submitted).toEqual(["ship it"]);
  });

  it("keeps a narrow direct Task route Send button clear of the FAB and clickable", async () => {
    await page.viewport(640, 640);
    const submitted: string[] = [];

    render(
      <ShellHarness chatSidebarOpen={false}>
        <ChatSurface
          onSubmitted={(text) => submitted.push(text)}
          testId="narrow-task-route"
        />
      </ShellHarness>
    );

    const { sendButton } = expectSendClearsFab("narrow-task-route");
    await userEvent.click(sendButton);
    expect(submitted).toEqual(["ship it"]);
  });

  it("keeps the composer aligned with messages on wide and transition widths without overlapping the FAB", async () => {
    await page.viewport(1280, 720);
    render(
      <ShellHarness chatSidebarOpen={false}>
        <ChatSurface testId="wide-task-route" />
      </ShellHarness>
    );

    // Wide pane (1280px >= 888px): zero horizontal shift relative to the message column.
    const wide = expectSendClearsFab("wide-task-route");
    const wideMessage = document
      .querySelector<HTMLElement>('[data-testid="wide-task-route-message"]')!
      .getBoundingClientRect();
    expect(Math.abs(wide.composerRect.left - wideMessage.left)).toBeLessThanOrEqual(1);
    expect(Math.abs(wide.composerRect.right - wideMessage.right)).toBeLessThanOrEqual(
      1
    );

    // Transition width (840px): left edge stays locked to messages while right edge stops 12px clear of the FAB.
    await page.viewport(840, 720);
    const mid = expectSendClearsFab("wide-task-route");
    const midMessage = document
      .querySelector<HTMLElement>('[data-testid="wide-task-route-message"]')!
      .getBoundingClientRect();
    expect(Math.abs(mid.composerRect.left - midMessage.left)).toBeLessThanOrEqual(1);
  });

  it("clears the FAB inside a narrow Tasks Feed drilled-in column", async () => {
    await page.viewport(640, 640);
    const submitted: string[] = [];

    render(
      <ShellHarness chatSidebarOpen={false}>
        <div className="flex min-h-0 flex-1 flex-col" data-slot="task-feed-narrow-view">
          <div className="mx-lg mb-lg flex min-h-0 flex-1 flex-col overflow-hidden rounded-xl">
            <ChatSurface
              onSubmitted={(text) => submitted.push(text)}
              testId="narrow-feed-chat"
              variant="rail"
            />
          </div>
        </div>
      </ShellHarness>
    );

    const { sendButton } = expectSendClearsFab("narrow-feed-chat");
    await userEvent.click(sendButton);
    expect(submitted).toEqual(["ship it"]);
  });

  it("keeps the Right Sidebar composer and the Floating Router's own composer symmetric", async () => {
    await page.viewport(1100, 640);

    render(
      <ShellHarness
        chatSidebarOpen
        sidebar={
          <aside
            className="comma-chat-sidebar flex min-h-0 shrink-0 flex-col bg-main-panel-bg"
            style={{ width: 380 }}
          >
            <ChatSurface sendLabel="Send sidebar" testId="sidebar-chat" />
          </aside>
        }
      >
        <ChatSurface testId="route-beside-sidebar" />
      </ShellHarness>
    );

    // Route outlet beside open Right Sidebar still clears the FAB.
    expectSendClearsFab("route-beside-sidebar");

    // Right Sidebar is outside .comma-route-outlet and keeps symmetric padding (no FAB clearance).
    const sidebarFrame = document.querySelector<HTMLElement>(
      '[data-testid="sidebar-chat-composer-frame"]'
    )!;
    expect(getComputedStyle(sidebarFrame).paddingInlineEnd).toBe("0px");

    // Inside .comma-router-floating-layer, the popover body keeps symmetric padding too.
    const floatingPopoverBody = document.querySelector<HTMLElement>(
      ".comma-router-popover-body"
    )!;
    const probeHost = document.createElement("div");
    probeHost.className = "comma-chat-route";
    probeHost.dataset.variant = "home";
    probeHost.innerHTML =
      '<div class="comma-chat-composer-zone"><div class="comma-chat-composer-frame"></div></div>';
    floatingPopoverBody.append(probeHost);
    try {
      const floatingFrame = probeHost.querySelector<HTMLElement>(
        ".comma-chat-composer-frame"
      )!;
      expect(getComputedStyle(floatingFrame).paddingInlineEnd).toBe("0px");
    } finally {
      probeHost.remove();
    }
  });
});
