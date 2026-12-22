import { flush } from "@comma/test-utils/fake-clock";
import { fireEvent, render, screen } from "@comma/test-utils/render";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { stubProperty } from "@comma/test-utils/stub-property";
import { replyState } from "@comma/core/chat";
import type { ChatMessage, ConversationChannelState } from "@comma/core/chat";
import { messageMarkdown } from "@comma/core/markdown";
import { Toaster } from "@comma/ui/components/toast";
import {
  RouterProvider,
  createMemoryHistory,
  createRootRoute,
  createRouter,
} from "@tanstack/react-router";
import { describe, expect, it, vi } from "vitest";
import { fixedDraftSource } from "../../composer/conversationDraft";
import { ConversationView } from "../ConversationView";

const text = "Code 482910. [Mail](https://mail.example.com/1)";
const parts: ChatMessage["parts"] = [
  { kind: "markdown", text: "Code " },
  {
    kind: "verification-code",
    code: "482910",
    matchedText: "482910",
    messageId: "msg_code",
    service: "Acme Cloud",
  },
  { kind: "markdown", text: ". [Mail](https://mail.example.com/1)" },
];

const receipt = (action: string) => ({
  groupId: "grp_1",
  conversationId: "cnv_1",
  messageId: "msg_code",
  action,
});

async function show({
  eligible,
  live = true,
  writeText = vi.fn().mockResolvedValue(undefined),
}: {
  eligible?: ChatMessage["proactiveReceiptEligible"];
  live?: boolean;
  writeText?: ReturnType<typeof vi.fn>;
}) {
  stubProperty(navigator, "clipboard", { configurable: true, value: { writeText } });
  const message: ChatMessage = {
    actorRole: "router",
    attachments: [],
    createdAt: 1,
    delivery: "sent",
    markdown: messageMarkdown(parts!) as ChatMessage["markdown"],
    messageId: "msg_code",
    parts,
    refs: [],
    role: "assistant",
    source: "server",
    status: "completed",
    text,
    ...(eligible ? { proactiveReceiptEligible: eligible } : {}),
  };
  const state = {
    awaitingReply: false,
    awaitingTimedOut: false,
    connection: "live",
    conversation: {
      id: "cnv_1",
      group_id: "grp_1",
      kind: "user_chat",
      title: "Home",
      status: "completed",
    },
    draft: "",
    draftAttachments: [],
    lastBackoffMs: 0,
    messages: [message],
    pending: [],
    serverMessages: [],
    status: "ready",
  } as unknown as ConversationChannelState;
  state.reply = replyState(state);
  const onOpenInCommaBrowser = vi.fn();
  const core = createScriptedCore();
  const router = createRouter({
    routeTree: createRootRoute({
      component: () => (
        <ConversationView
          actions={{
            attachFiles: vi.fn(),
            discard: vi.fn(),
            refresh: vi.fn(),
            removeAttachment: vi.fn(),
            retry: vi.fn(),
            retryAttachment: vi.fn(),
            send: vi.fn(),
            setDraft: vi.fn(),
          }}
          draftSource={fixedDraftSource("")}
          live={live}
          onOpenInCommaBrowser={onOpenInCommaBrowser}
          state={state}
        />
      ),
    }),
    history: createMemoryHistory({ initialEntries: ["/"] }),
  });
  render(
    core.wrap(
      <>
        <RouterProvider router={router} />
        <Toaster />
      </>
    )
  );
  const link = await screen.findByRole("link", { name: "Mail" });
  return {
    code: screen.queryByTestId("chat-verification-code")!,
    link,
    onOpenInCommaBrowser,
    receipts: () =>
      core.sent
        .filter(([name]) => name === "chat.recordProactiveInteraction")
        .map(([, params]) => params),
    writeText,
  };
}

async function chooseLinkMenu(link: HTMLElement, name: string) {
  fireEvent.contextMenu(link);
  fireEvent.click(await screen.findByRole("menuitem", { name }));
  await flush();
}

describe("a proactive message in Home", () => {
  it("copies its code, and the receipt does not hold the code", async () => {
    const { code, receipts, writeText } = await show({ eligible: "code" });
    fireEvent.click(code);
    await flush();
    expect(writeText).toHaveBeenCalledExactlyOnceWith("482910");
    expect(receipts()).toEqual([receipt("copied")]);
  });

  it("sends a receipt when its link opens, by a press or from the link's menu", async () => {
    const { link, onOpenInCommaBrowser, receipts } = await show({ eligible: "link" });
    fireEvent.click(link);
    await flush();
    expect(onOpenInCommaBrowser).toHaveBeenCalledOnce();
    expect(receipts()).toEqual([receipt("link_opened")]);
    await chooseLinkMenu(link, "Copy Link");
    expect(receipts()).toHaveLength(1);
    await chooseLinkMenu(link, "Open in Comma");
    expect(receipts()).toEqual([receipt("link_opened"), receipt("link_opened")]);
  });

  it("offers the selected code when the clipboard refuses it, without a receipt", async () => {
    const { code, receipts } = await show({
      eligible: "code",
      writeText: vi.fn().mockRejectedValue(new Error("denied")),
    });
    fireEvent.click(code);
    expect(await screen.findByText(/The code is selected/)).toBeInTheDocument();
    expect(window.getSelection()?.toString()).toBe("482910");
    expect(receipts()).toEqual([]);
  });

  it.each([
    ["any other message", {}],
    ["a conversation that is not live", { eligible: "code", live: false }],
  ] as const)("sends no receipt for %s", async (_name, options) => {
    const { code, link, receipts, writeText } = await show(options);
    fireEvent.click(code);
    fireEvent.click(link);
    await flush();
    expect(writeText).toHaveBeenCalledOnce();
    expect(receipts()).toEqual([]);
  });
});
