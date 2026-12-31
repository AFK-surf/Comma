import { fireEvent, render, waitFor } from "@comma/test-utils/render";
import { describe, expect, it, vi } from "vitest";
import type { ChatMessage, ChatReplyPreview } from "@comma/chat-contract";
import { MessageReplyPreview } from "../../rows/assistant/MessageReplyPreview";
import {
  ThreadDefaultActorRoleContext,
  ThreadReplyActionsContext,
} from "../../threadContexts";

function renderPreview(props: {
  target?: ChatMessage;
  preview?: ChatReplyPreview;
  canLoad?: boolean;
  defaultRole?: ChatMessage["actorRole"];
  reveal?: (messageId: string, sourceId: string) => Promise<void>;
}) {
  const reveal = props.reveal ?? vi.fn(async () => {});
  const result = render(
    <ThreadDefaultActorRoleContext.Provider value={props.defaultRole ?? "router"}>
      <ThreadReplyActionsContext.Provider
        value={{
          canLoad: props.canLoad ?? true,
          hover: vi.fn(),
          leave: vi.fn(),
          reveal,
        }}
      >
        <MessageReplyPreview
          preview={props.preview}
          sourceId="reply-1"
          target={props.target}
          targetId="origin-1"
        />
      </ThreadReplyActionsContext.Provider>
    </ThreadDefaultActorRoleContext.Provider>
  );
  return { ...result, reveal };
}

describe("MessageReplyPreview", () => {
  it.each([
    [
      " Meeting detected. Waiting for recording. ",
      "Meeting detected. Waiting for recording.",
    ],
    [" Process this saved meeting recording in THIS Task.", "Meeting recording saved."],
    [
      " Meeting audio saved. Smart summary is off. ",
      "Meeting audio saved. Smart summary is off.",
    ],
    [
      " Could not import the meeting recording from the desktop device after retries.",
      "Keep Comma open on the recording device",
    ],
    ["Sending Robin to join the meeting…", "Sending Robin to join the meeting…"],
  ])("maps off-window reply excerpts: %s", (text, expected) => {
    const { container } = renderPreview({
      preview: {
        role: "user",
        actorType: "user",
        messageId: "origin-1",
        text,
      },
    });
    expect(container).toHaveTextContent(expected);
  });

  it("renders server replyPreview text when target is off-window and still triggers reveal on click", async () => {
    const { getByRole, reveal } = renderPreview({
      preview: {
        messageId: "origin-1",
        role: "user",
        actorType: "user",
        createdBy: "usr1_owner",
        text: "帮我生成两张 App 浅色模式对比截图",
      },
    });
    const button = getByRole("button");
    expect(button.textContent).toContain("帮我生成两张 App 浅色模式对比截图");
    expect((button as HTMLButtonElement).disabled).toBe(false);
    fireEvent.click(button);
    await waitFor(() => {
      expect(reveal).toHaveBeenCalledWith("origin-1", "reply-1");
    });
  });

  it("falls back to attachmentName, then attachment label, and load-earlier when no preview exists", () => {
    const named = renderPreview({
      preview: {
        messageId: "origin-1",
        role: "user",
        actorType: "user",
        text: "",
        attachmentName: "spec.pdf",
      },
    });
    expect(named.getByRole("button").textContent).toContain("spec.pdf");
    named.unmount();

    const nameless = renderPreview({
      preview: {
        messageId: "origin-1",
        role: "user",
        actorType: "user",
        text: "",
      },
    });
    expect(nameless.getByRole("button").textContent).toBeTruthy();
    expect(nameless.getByRole("button").textContent).not.toContain("earlier");
    nameless.unmount();

    const none = renderPreview({});
    expect(none.getByRole("button").textContent).toBeTruthy();
    none.unmount();
  });

  it("prefers loaded target text over server preview when both are present", () => {
    const loadedTarget: ChatMessage = {
      messageId: "origin-1",
      role: "user",
      actorType: "user",
      delivery: "sent",
      source: "server",
      text: "Loaded original text",
      attachments: [],
      refs: [],
    };
    const { getByRole } = renderPreview({
      target: loadedTarget,
      preview: {
        messageId: "origin-1",
        role: "user",
        actorType: "user",
        text: "Stale preview text",
      },
    });
    expect(getByRole("button").textContent).toContain("Loaded original text");
    expect(getByRole("button").textContent).not.toContain("Stale preview text");
  });
});
