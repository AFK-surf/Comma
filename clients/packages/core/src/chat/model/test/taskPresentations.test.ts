import type { ChatMessage } from "../conversationChannel.ts";
import { messageMarkdown } from "../../../markdown/index.ts";
import { describe, expect, it } from "vitest";
import {
  messageTaskPresentations,
  stripRedundantInlineTaskLists,
} from "../taskPresentations.ts";

function assistantMessage(
  messageId: string,
  {
    inlineIds = [],
    refIds = [],
    nonTaskRefIds = [],
  }: {
    inlineIds?: readonly string[];
    refIds?: readonly string[];
    nonTaskRefIds?: readonly string[];
  }
): ChatMessage {
  return {
    attachments: [],
    blocksKey: undefined,
    clientRequestId: undefined,
    createdAt: 1,
    createdBy: undefined,
    delivery: "sent",
    error: undefined,
    messageId,
    parts: inlineIds.map((conversationId) => ({
      kind: "inline-task" as const,
      task: { conversationId, title: conversationId, unavailable: false },
    })),
    refs: [
      ...refIds.map((conversationId) => ({
        conversationId,
        kind: "agent_task" as const,
        title: conversationId,
      })),
      ...nonTaskRefIds.map((conversationId) => ({
        conversationId,
        kind: "user_chat" as const,
        title: conversationId,
      })),
    ],
    role: "assistant",
    source: "server",
    status: "completed",
    text: "",
  };
}

describe("messageTaskPresentations", () => {
  it("shows 1 or 2 new Tasks as cards and 3+ Tasks as a list view", () => {
    const map = messageTaskPresentations([
      assistantMessage("one", { inlineIds: ["a"] }),
      assistantMessage("two", { inlineIds: ["b", "c"] }),
      assistantMessage("three", { inlineIds: ["d", "e", "f"] }),
    ]);

    expect(map.get("one")?.mode).toBe("cards");
    expect(map.get("one")?.tasks.map((task) => task.conversationId)).toEqual(["a"]);

    expect(map.get("two")?.mode).toBe("cards");
    expect(map.get("two")?.tasks.map((task) => task.conversationId)).toEqual([
      "b",
      "c",
    ]);

    expect(map.get("three")?.mode).toBe("list");
    expect(map.get("three")?.tasks.map((task) => task.conversationId)).toEqual([
      "d",
      "e",
      "f",
    ]);
  });

  it("always shows block-level agent_task refs even when Tasks were seen earlier", () => {
    const map = messageTaskPresentations([
      assistantMessage("first", { inlineIds: ["a"] }),
      assistantMessage("second", { inlineIds: ["b"] }),
      assistantMessage("third", { inlineIds: ["c"] }),
      assistantMessage("listed", { refIds: ["a", "b", "c"] }),
      assistantMessage("pair-ref", { refIds: ["a", "b"], nonTaskRefIds: ["chat_1"] }),
    ]);

    expect(map.get("listed")?.mode).toBe("list");
    expect(map.get("listed")?.tasks.map((task) => task.conversationId)).toEqual([
      "a",
      "b",
      "c",
    ]);
    expect(map.get("pair-ref")?.mode).toBe("cards");
    expect(map.get("pair-ref")?.tasks.map((task) => task.conversationId)).toEqual([
      "a",
      "b",
    ]);
  });

  it("promotes 3+ already-seen inline Tasks into a list view, while 1-2 repeated prose mentions stay chips only", () => {
    const proseOne: ChatMessage = {
      ...assistantMessage("repeat-one", {}),
      parts: [
        { kind: "markdown", text: "Progress on " },
        {
          kind: "inline-task",
          task: { conversationId: "a", title: "a", unavailable: false },
        },
        { kind: "markdown", text: " looks good." },
      ],
    };
    const proseTwo: ChatMessage = {
      ...assistantMessage("repeat-two", {}),
      parts: [
        { kind: "markdown", text: "Compared " },
        {
          kind: "inline-task",
          task: { conversationId: "a", title: "a", unavailable: false },
        },
        { kind: "markdown", text: " with " },
        {
          kind: "inline-task",
          task: { conversationId: "b", title: "b", unavailable: false },
        },
        { kind: "markdown", text: " and found no regression." },
      ],
    };
    const map = messageTaskPresentations([
      assistantMessage("seed", { refIds: ["a", "b", "c"] }),
      proseOne,
      proseTwo,
      assistantMessage("repeat-three", { inlineIds: ["a", "b", "c"] }),
    ]);

    expect(map.has("repeat-one")).toBe(false);
    expect(map.has("repeat-two")).toBe(false);
    expect(map.get("repeat-three")?.mode).toBe("list");
    expect(map.get("repeat-three")?.tasks.map((task) => task.conversationId)).toEqual([
      "a",
      "b",
      "c",
    ]);
  });

  it("promotes repeated 1-2 Task pure lists to cards so listing existing Tasks never stays inline", () => {
    const bulletParts = [
      { kind: "markdown" as const, text: "最近的两个任务：\n\n- " },
      {
        kind: "inline-task" as const,
        task: { conversationId: "a", title: "Alpha", unavailable: false },
      },
      { kind: "markdown" as const, text: "\n- " },
      {
        kind: "inline-task" as const,
        task: { conversationId: "b", title: "Beta", unavailable: false },
      },
    ];
    const bulletTree = messageMarkdown(bulletParts);
    const repeatList: ChatMessage = {
      ...assistantMessage("repeat-list", {}),
      markdown: bulletTree as ChatMessage["markdown"],
      parts: bulletParts,
    };

    const map = messageTaskPresentations([
      assistantMessage("first", { refIds: ["a", "b"] }),
      repeatList,
    ]);

    expect(map.get("first")?.mode).toBe("cards");
    expect(map.get("repeat-list")?.mode).toBe("cards");
    expect(map.get("repeat-list")?.tasks.map((task) => task.conversationId)).toEqual([
      "a",
      "b",
    ]);

    const stripped = stripRedundantInlineTaskLists(
      bulletTree,
      bulletParts,
      new Set(map.get("repeat-list")!.tasks.map((task) => task.conversationId))
    );
    expect(stripped.some((node) => Array.isArray(node) && node[0] === "list")).toBe(
      false
    );
    expect(stripped).toHaveLength(1);
  });

  it("keeps all Tasks in original order when a 3+ inline list mixes previously seen and unseen Tasks", () => {
    const map = messageTaskPresentations([
      assistantMessage("pair", { inlineIds: ["t1", "t2"] }),
      assistantMessage("mixed-list", {
        inlineIds: ["t1", "t2", "t3", "t4", "t5", "t6"],
      }),
    ]);

    expect(map.get("pair")?.mode).toBe("cards");
    expect(map.get("pair")?.tasks.map((task) => task.conversationId)).toEqual([
      "t1",
      "t2",
    ]);
    expect(map.get("mixed-list")?.mode).toBe("list");
    expect(map.get("mixed-list")?.tasks.map((task) => task.conversationId)).toEqual([
      "t1",
      "t2",
      "t3",
      "t4",
      "t5",
      "t6",
    ]);
  });

  it("ignores user messages except Quick Chat", () => {
    const userMsg: ChatMessage = {
      ...assistantMessage("u1", { inlineIds: ["a", "b", "c"] }),
      role: "user",
    };
    const quickChat: ChatMessage = {
      ...assistantMessage("q1", { inlineIds: ["q"] }),
      messageType: "quick_chat",
      role: "user",
    };
    const map = messageTaskPresentations([userMsg, quickChat]);

    expect(map.has("u1")).toBe(false);
    expect(map.get("q1")?.mode).toBe("cards");
    expect(map.get("q1")?.tasks.map((task) => task.conversationId)).toEqual(["q"]);
  });
});

describe("stripRedundantInlineTaskLists", () => {
  it("removes a bare bullet list of listed inline Tasks while keeping the intro line", () => {
    const parts = [
      { kind: "markdown" as const, text: "最近更新的 3 个任务：\n\n- " },
      {
        kind: "inline-task" as const,
        task: { conversationId: "t1", title: "Alpha", unavailable: false },
      },
      { kind: "markdown" as const, text: "\n- " },
      {
        kind: "inline-task" as const,
        task: { conversationId: "t2", title: "Beta", unavailable: false },
      },
      { kind: "markdown" as const, text: "\n- " },
      {
        kind: "inline-task" as const,
        task: { conversationId: "t3", title: "Gamma", unavailable: false },
      },
    ];
    const tree = messageMarkdown(parts);
    const stripped = stripRedundantInlineTaskLists(
      tree,
      parts,
      new Set(["t1", "t2", "t3"])
    );

    expect(tree.some((node) => Array.isArray(node) && node[0] === "list")).toBe(true);
    expect(stripped.some((node) => Array.isArray(node) && node[0] === "list")).toBe(
      false
    );
    expect(stripped).toHaveLength(1);
  });

  it("also strips bare 1-2 Task bullet lists and bare 2-Task paragraphs when Tasks are presented below", () => {
    const bulletParts = [
      { kind: "markdown" as const, text: "已创建 2 个任务：\n\n- " },
      {
        kind: "inline-task" as const,
        task: { conversationId: "t1", title: "Alpha", unavailable: false },
      },
      { kind: "markdown" as const, text: "\n- " },
      {
        kind: "inline-task" as const,
        task: { conversationId: "t2", title: "Beta", unavailable: false },
      },
    ];
    const bulletTree = messageMarkdown(bulletParts);
    const strippedBullet = stripRedundantInlineTaskLists(
      bulletTree,
      bulletParts,
      new Set(["t1", "t2"])
    );
    expect(
      strippedBullet.some((node) => Array.isArray(node) && node[0] === "list")
    ).toBe(false);
    expect(strippedBullet).toHaveLength(1);

    const paraParts = [
      { kind: "markdown" as const, text: "已创建：\n\n" },
      {
        kind: "inline-task" as const,
        task: { conversationId: "t1", title: "Alpha", unavailable: false },
      },
      { kind: "markdown" as const, text: "、" },
      {
        kind: "inline-task" as const,
        task: { conversationId: "t2", title: "Beta", unavailable: false },
      },
    ];
    const paraTree = messageMarkdown(paraParts);
    const strippedPara = stripRedundantInlineTaskLists(
      paraTree,
      paraParts,
      new Set(["t1", "t2"])
    );
    expect(strippedPara).toHaveLength(1);
  });

  it("keeps bullet items that carry extra explanatory text", () => {
    const parts = [
      { kind: "markdown" as const, text: "- " },
      {
        kind: "inline-task" as const,
        task: { conversationId: "t1", title: "Alpha", unavailable: false },
      },
      { kind: "markdown" as const, text: " — blocked on OAuth\n- " },
      {
        kind: "inline-task" as const,
        task: { conversationId: "t2", title: "Beta", unavailable: false },
      },
      { kind: "markdown" as const, text: "\n- " },
      {
        kind: "inline-task" as const,
        task: { conversationId: "t3", title: "Gamma", unavailable: false },
      },
    ];
    const tree = messageMarkdown(parts);
    const stripped = stripRedundantInlineTaskLists(
      tree,
      parts,
      new Set(["t1", "t2", "t3"])
    );

    expect(stripped).toBe(tree);
  });
});
