import type { ChatMessage } from "@comma/core/chat";
import { expect, it, vi } from "vitest";
import { ChatTaskCards, messageTaskPresentations } from "../chatTaskCards";

function message(
  messageId: string,
  taskIds: readonly string[],
  role: ChatMessage["role"] = "assistant"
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
    parts: taskIds.map((conversationId) => ({
      kind: "inline-task",
      task: { conversationId, title: conversationId, unavailable: false },
    })),
    refs: [],
    role,
    source: "server",
    status: "completed",
    text: "",
  };
}

function withReferences(
  base: ChatMessage,
  conversationIds: readonly string[]
): ChatMessage {
  return {
    ...base,
    refs: conversationIds.map((conversationId) => ({
      conversationId,
      kind: "agent_task" as const,
      title: conversationId,
    })),
  };
}

it("shows 1 or 2 new Tasks as cards and 3+ Tasks as a list view", () => {
  const presentations = messageTaskPresentations([
    message("ask", ["mentioned"], "user"),
    message("created-one", ["a"]),
    message("created-two", ["b", "c"]),
    message("created-three", ["d", "e", "f"]),
    message("again", ["a"]),
    message("new", ["mentioned"]),
  ]);

  expect(presentations.get("created-one")).toMatchObject({
    mode: "cards",
    tasks: [{ conversationId: "a" }],
  });
  expect(presentations.get("created-two")).toMatchObject({
    mode: "cards",
    tasks: [{ conversationId: "b" }, { conversationId: "c" }],
  });
  expect(presentations.get("created-three")).toMatchObject({
    mode: "list",
    tasks: [{ conversationId: "d" }, { conversationId: "e" }, { conversationId: "f" }],
  });
  expect(presentations.has("again")).toBe(false);
  expect(presentations.get("new")).toMatchObject({
    mode: "cards",
    tasks: [{ conversationId: "mentioned" }],
  });
});

it("always presents block-level agent_task refs as cards (1-2) or list view (3+)", () => {
  const presentations = messageTaskPresentations([
    withReferences(message("ref-one", []), ["a"]),
    message("later-inline", ["a"]),
    withReferences(message("pair", ["b"]), ["c"]),
    withReferences(message("same", ["d"]), ["d"]),
    withReferences(message("listed-existing", []), ["a", "b", "c", "d"]),
  ]);

  expect(presentations.get("ref-one")).toMatchObject({
    mode: "cards",
    tasks: [{ conversationId: "a" }],
  });
  expect(presentations.has("later-inline")).toBe(false);
  expect(presentations.get("pair")).toMatchObject({
    mode: "cards",
    tasks: [{ conversationId: "c" }, { conversationId: "b" }],
  });
  expect(presentations.get("same")).toMatchObject({
    mode: "cards",
    tasks: [{ conversationId: "d" }],
  });
  expect(presentations.get("listed-existing")).toMatchObject({
    mode: "list",
    tasks: [
      { conversationId: "a" },
      { conversationId: "b" },
      { conversationId: "c" },
      { conversationId: "d" },
    ],
  });
});

it("gives cards to new Tasks named beside earlier ones and ignores unavailable chips", () => {
  const base = message("beside-unavailable", ["e"]);
  const unavailable: ChatMessage = {
    ...base,
    parts: [
      ...(base.parts ?? []),
      { kind: "inline-task", task: { unavailable: true } },
    ],
  };
  const presentations = messageTaskPresentations([
    message("created", ["a"]),
    message("follow-up", ["b", "a"]),
    withReferences(message("referenced", ["c"]), ["a"]),
    message("pair", ["a", "d", "f"]),
    unavailable,
  ]);

  expect(presentations.get("created")?.tasks.map((t) => t.conversationId)).toEqual([
    "a",
  ]);
  expect(presentations.get("follow-up")?.tasks.map((t) => t.conversationId)).toEqual([
    "b",
  ]);
  expect(presentations.get("referenced")?.tasks.map((t) => t.conversationId)).toEqual([
    "a",
    "c",
  ]);
  expect(presentations.get("pair")).toMatchObject({
    mode: "list",
    tasks: [{ conversationId: "a" }, { conversationId: "d" }, { conversationId: "f" }],
  });
  expect(
    presentations.get("beside-unavailable")?.tasks.map((t) => t.conversationId)
  ).toEqual(["e"]);
});

it("gives a person's Quick Chat message the card of the Task it started", () => {
  const spoken = { ...message("spoken", ["a"], "user"), messageType: "quick_chat" };
  const presentations = messageTaskPresentations([
    spoken,
    message("ask", ["b"], "user"),
    message("reply", ["a", "b"]),
  ]);

  expect(presentations.get("spoken")?.tasks.map((t) => t.conversationId)).toEqual([
    "a",
  ]);
  expect(presentations.get("reply")?.tasks.map((t) => t.conversationId)).toEqual(["b"]);
});

it("follows the Workers of the two most recently created running card Tasks, not list rows", () => {
  const cards = new ChatTaskCards();
  cards.update(
    [
      message("one", ["a"]),
      message("two", ["b"]),
      message("three", ["c"]),
      withReferences(message("list", []), ["x", "y", "z"]),
    ],
    true
  );
  const [, , releaseC] = ["a", "b", "c", "x"].map((id) => cards.holdRunning(id));

  expect(["a", "b", "c", "x"].map((id) => cards.follows(id))).toEqual([
    false,
    true,
    true,
    false,
  ]);

  releaseC!();
  expect(["a", "b", "c", "x"].map((id) => cards.follows(id))).toEqual([
    true,
    true,
    false,
    false,
  ]);
});

it("keeps following a Task while another card of it still shows it running", () => {
  const cards = new ChatTaskCards();
  cards.update([message("one", ["a"])], true);
  const releaseTranscriptCard = cards.holdRunning("a");
  cards.holdRunning("a")();

  expect(cards.follows("a")).toBe(true);
  releaseTranscriptCard();
  expect(cards.follows("a")).toBe(false);
});

it("follows no Worker while the surface is not shown", () => {
  const cards = new ChatTaskCards();
  cards.update([message("one", ["a"])], false);
  cards.holdRunning("a");

  expect(cards.follows("a")).toBe(false);
});

it("notifies no row when a message without a new Task arrives", () => {
  const cards = new ChatTaskCards();
  const first = [message("one", ["a"])];
  cards.update(first, true);
  const listener = vi.fn();
  cards.subscribe(listener);

  cards.update([...first, message("reply", [])], true);

  expect(cards.presentationOf("one")?.tasks.map((t) => t.conversationId)).toEqual([
    "a",
  ]);
  expect(listener).not.toHaveBeenCalled();
});
