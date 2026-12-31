import type { ChatMessage } from "@comma/core/chat";
import { describe, expect, it } from "vitest";
import {
  extractTaskWhiteboardMediaItems,
  resolveRouterMediaTargetTask,
} from "../routerMediaTargetTask";

function msg(
  overrides: Partial<ChatMessage> & { messageId: string; role: string }
): ChatMessage {
  return {
    attachments: [],
    delivery: "sent",
    refs: [],
    source: "server",
    text: "",
    ...overrides,
  } as ChatMessage;
}

describe("resolveRouterMediaTargetTask", () => {
  it("1. prefers the last valid Task in the message's own refs or non-unavailable inline-task parts", () => {
    const messages = [
      msg({
        messageId: "m1",
        role: "assistant",
        refs: [
          {
            kind: "agent_task",
            conversationId: "task_ref_1",
            groupId: "g1",
            title: "Ref 1",
          },
          {
            kind: "agent_task",
            conversationId: "task_ref_2",
            groupId: "g1",
            title: "Ref 2",
          },
        ],
        parts: [
          {
            kind: "inline-task",
            task: {
              conversationId: "task_part_1",
              groupId: "g1",
              title: "Part 1",
              unavailable: false,
            },
          },
          {
            kind: "inline-task",
            task: {
              conversationId: "task_unavailable",
              groupId: "g1",
              title: "Gone",
              unavailable: true,
            },
          },
        ],
      }),
    ];
    expect(resolveRouterMediaTargetTask(messages, "m1")).toEqual({
      conversationId: "task_part_1",
      groupId: "g1",
      title: "Part 1",
    });
  });

  it("2. resolves from the message directly referenced by replyToMessageId", () => {
    const messages = [
      msg({
        messageId: "m_root",
        role: "assistant",
        refs: [{ kind: "agent_task", conversationId: "task_root", title: "Root Task" }],
      }),
      msg({ messageId: "m_user", role: "user", text: "unrelated" }),
      msg({
        messageId: "m_media",
        role: "assistant",
        replyToMessageId: "m_root",
      }),
    ];
    expect(resolveRouterMediaTargetTask(messages, "m_media")).toEqual({
      conversationId: "task_root",
      title: "Root Task",
    });
  });

  it("3. resolves from an earlier assistant sibling sharing the same replyToMessageId", () => {
    const messages = [
      msg({ messageId: "m_thread_root", role: "user", text: "Make a poster" }),
      msg({
        messageId: "m_announce",
        role: "assistant",
        replyToMessageId: "m_thread_root",
        refs: [{ kind: "agent_task", conversationId: "task_poster", title: "Poster" }],
      }),
      msg({
        messageId: "m_other_thread",
        role: "assistant",
        replyToMessageId: "m_other",
        refs: [{ kind: "agent_task", conversationId: "task_wrong", title: "Wrong" }],
      }),
      msg({
        messageId: "m_media",
        role: "assistant",
        replyToMessageId: "m_thread_root",
      }),
    ];
    expect(resolveRouterMediaTargetTask(messages, "m_media")).toEqual({
      conversationId: "task_poster",
      title: "Poster",
    });
  });

  it("4. resolves from contiguous preceding assistant messages when replyToMessageId is absent", () => {
    const messages = [
      msg({ messageId: "m_u1", role: "user", text: "Draw cat" }),
      msg({
        messageId: "m_a1",
        role: "assistant",
        refs: [{ kind: "agent_task", conversationId: "task_cat", title: "Cat" }],
      }),
      msg({ messageId: "m_a2", role: "assistant", text: "Here is the result:" }),
    ];
    expect(resolveRouterMediaTargetTask(messages, "m_a2")).toEqual({
      conversationId: "task_cat",
      title: "Cat",
    });
  });

  it("5. stops immediately at any user message and never jumps to an unrelated older Task", () => {
    const messages = [
      msg({
        messageId: "m_old_task",
        role: "assistant",
        refs: [{ kind: "agent_task", conversationId: "task_old", title: "Old" }],
      }),
      msg({ messageId: "m_user_turn", role: "user", text: "Show me something else" }),
      msg({ messageId: "m_media", role: "assistant", text: "Here you go" }),
    ];
    expect(resolveRouterMediaTargetTask(messages, "m_media")).toBeUndefined();
  });
});

describe("extractTaskWhiteboardMediaItems", () => {
  it("leaves unnamed attachments untitled in batch imports", () => {
    const items = extractTaskWhiteboardMediaItems([
      msg({
        messageId: "m_blank",
        role: "assistant",
        attachments: [
          { blockType: "image", attachmentIndex: 0, mimeType: "image/png" },
          { blockType: "file", attachmentIndex: 1, mimeType: "video/mp4" },
        ],
      }),
    ]);
    expect(items.map((item) => item.fileName)).toEqual(["", ""]);
  });

  it("extracts completed assistant image/video attachments in chronological order and deduplicates by source and blob UUID", () => {
    const messages = [
      msg({
        messageId: "m_user",
        role: "user",
        attachments: [
          {
            blockType: "image",
            attachmentIndex: 0,
            fileName: "user.png",
            mimeType: "image/png",
          },
        ],
      }),
      msg({
        messageId: "m_a1",
        role: "assistant",
        attachments: [
          {
            blockType: "image",
            attachmentIndex: 0,
            fileName: "one.png",
            mimeType: "image/png",
            blobRef: { kind: "blob", hash: "sha256:1", size: 128, uuid: "blob-1" },
          },
          {
            blockType: "file",
            attachmentIndex: 1,
            fileName: "notes.pdf",
            mimeType: "application/pdf",
          },
          {
            blockType: "image",
            attachmentIndex: 2,
            fileName: "uploading.png",
            mimeType: "image/png",
            uploadingId: "up_1",
          },
        ],
      }),
      msg({
        messageId: "m_a2",
        role: "assistant",
        attachments: [
          {
            blockType: "image",
            attachmentIndex: 0,
            fileName: "dup-blob.png",
            mimeType: "image/png",
            blobRef: { kind: "blob", hash: "sha256:1", size: 128, uuid: "blob-1" },
          },
          {
            blockType: "file",
            attachmentIndex: 1,
            fileName: "clip.mp4",
            mimeType: "video/mp4",
            blobRef: { kind: "blob", hash: "sha256:2", size: 256, uuid: "blob-2" },
          },
        ],
      }),
    ];

    const items = extractTaskWhiteboardMediaItems(messages);
    expect(items).toEqual([
      {
        kind: "image",
        messageId: "m_a1",
        attachmentIndex: 0,
        fileName: "one.png",
        mimeType: "image/png",
        blobUuid: "blob-1",
      },
      {
        kind: "video",
        messageId: "m_a2",
        attachmentIndex: 1,
        fileName: "clip.mp4",
        mimeType: "video/mp4",
        blobUuid: "blob-2",
      },
    ]);
  });
});
