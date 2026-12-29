import type { ChatPanelMediaSurface } from "@comma/ui/components/chat-panel";
import { fireEvent, render, screen } from "@comma/test-utils/render";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { useEffect, useRef, type ComponentProps, type ReactNode } from "react";
import { expect, it, vi } from "vitest";
import {
  createTestCommaAuthValue,
  testProductLease,
} from "../../../test/productInboxProjectionHarness";
import { CommaAuthContext } from "../../auth-context";
import { ChatSidebarProvider } from "../../chat-sidebar/ChatSidebarContext";
import { ChatProvider } from "../../chat/ChatProvider";
import type { ConversationView } from "../../chat/conversation/ConversationView";
import { CommaCenterStatusProvider } from "../../sidebar/CommaCenterStatusContext";
import { FloatingRouterChatHost } from "../FloatingRouterChat";
import { RouterChatFloatingProvider } from "../RouterChatFloatingContext";

/** A conversation down to its composer, which takes the keys as asked. */
function Conversation({
  composerPresentation,
}: ComponentProps<typeof ConversationView>) {
  const composer = useRef<HTMLInputElement | null>(null);
  const focusRequest = composerPresentation?.focusRequest ?? 0;
  useEffect(() => {
    if (focusRequest > 0) composer.current?.focus();
  }, [focusRequest]);
  return <input aria-label="Composer" ref={composer} />;
}

vi.mock("../../chat/conversation/ConversationView", () => ({
  ConversationView: Conversation,
}));

/** What a player in the window is given to come back by, as its mini player's button. */
function MediaSurface({
  children,
  reveal,
}: ChatPanelMediaSurface & { children: ReactNode }) {
  return (
    <>
      <button onClick={reveal}>Jump to message</button>
      {children}
    </>
  );
}

vi.mock("@comma/ui/components/chat-panel", async (importOriginal) => ({
  ...(await importOriginal<typeof import("@comma/ui/components/chat-panel")>()),
  ChatPanelMediaSurfaceProvider: MediaSurface,
}));

it("opens for its player's way back and leaves the keys to the message", async () => {
  const core = createScriptedCore({ values: () => undefined });
  render(
    core.wrap(
      <CommaAuthContext.Provider value={createTestCommaAuthValue()}>
        <ChatProvider productLease={testProductLease}>
          <CommaCenterStatusProvider>
            <RouterChatFloatingProvider enabled>
              <ChatSidebarProvider>
                <FloatingRouterChatHost />
              </ChatSidebarProvider>
            </RouterChatFloatingProvider>
          </CommaCenterStatusProvider>
        </ChatProvider>
      </CommaAuthContext.Provider>
    )
  );
  const layer = screen.getByTestId("floating-router-layer");
  fireEvent.click(screen.getByTestId("floating-router-button"));
  const composer = await screen.findByLabelText("Composer");
  expect(composer).toHaveFocus();
  fireEvent.click(screen.getByTestId("floating-router-close"));
  expect(layer).toHaveAttribute("data-open", "false");

  const back = screen.getByText("Jump to message");
  back.focus();
  fireEvent.click(back);
  expect(layer).toHaveAttribute("data-open", "true");
  expect(composer).not.toHaveFocus();
});
