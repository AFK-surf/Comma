import { describe, expect, it } from "vitest";
import type { ChatMessage } from "@comma/chat-contract";
import { messageRelationships, messageThreadRoots } from "../messageRelationships";

const message = (
  id: string,
  actorId: string,
  target?: string,
  root = target ?? id
): ChatMessage => ({
  messageId: id,
  actorId,
  actorRole: "worker",
  role: "assistant",
  text: id,
  replyToMessageId: target,
  threadRootMessageId: root,
  attachments: [],
  refs: [],
  delivery: "sent",
  source: "server",
});

const branchingThread = () => [
  { ...message("A", "user"), role: "user" },
  message("B", "worker-b", "A", "A"),
  message("C", "worker-c", "A", "A"),
  message("D", "router", "B", "A"),
  message("E", "worker-e", "C", "A"),
];

describe("message threads", () => {
  it("keeps branches in the owner's thread, including when parents and root are absent", () => {
    const messages = branchingThread();
    expect([...messageThreadRoots(messages).values()]).toEqual([
      "A",
      "A",
      "A",
      "A",
      "A",
    ]);
    const paged = [messages[3]!, messages[4]!, message("other", "router")];
    expect([...messageThreadRoots(paged)]).toEqual([
      ["D", "A"],
      ["E", "A"],
      ["other", "other"],
    ]);
  });

  it("does not reconstruct missing thread metadata from direct parents or transcript order", () => {
    const messages = branchingThread().map(
      ({ threadRootMessageId: _root, ...item }) => item
    );
    expect(new Set(messageThreadRoots(messages).values()).size).toBe(5);
    expect(messageRelationships(messages).replies.size).toBe(0);
  });
});

describe("message thread layout", () => {
  it("connects siblings and descendants along one spine instead of repeating parent edges", () => {
    const { replies } = messageRelationships(branchingThread());
    expect(
      [...replies.values()].map((r) => [r.messageId, r.targetId, r.presentation])
    ).toEqual([
      ["B", "A", "line"],
      ["C", "B", "line"],
      ["D", "C", "line"],
      ["E", "D", "line"],
    ]);
  });

  it("merges consecutive messages from the same sender and thread even with different parents", () => {
    const { positions, replies } = messageRelationships([
      message("A", "router"),
      message("B", "worker", "A", "A"),
      message("C", "worker", "B", "A"),
      message("D", "worker", "A", "A"),
      message("E", "worker", undefined, "E"),
    ]);
    expect(positions.get("B")).toEqual({
      first: true,
      last: false,
      avatarMessageId: "D",
    });
    expect(positions.get("C")).toEqual({
      first: false,
      last: false,
      avatarMessageId: "D",
    });
    expect(positions.get("D")).toEqual({
      first: false,
      last: true,
      avatarMessageId: "D",
    });
    expect(positions.get("E")?.first).toBe(true);
    expect([...replies.values()].map((r) => [r.messageId, r.sourceAnchorId])).toEqual([
      ["B", "D"],
    ]);
  });

  it("splits adjacent worker messages with distinct participantIds even when sharing actorId", () => {
    const lead1: ChatMessage = {
      ...message("M1", "worker-shared", "R0", "R0"),
      participantId: "ptc_lead",
    };
    const reviewer1: ChatMessage = {
      ...message("M2", "worker-shared", "R0", "R0"),
      participantId: "ptc_reviewer",
    };
    const reviewer2: ChatMessage = {
      ...message("M3", "worker-shared", "R0", "R0"),
      participantId: "ptc_reviewer",
    };
    const lead2: ChatMessage = {
      ...message("M4", "worker-shared", "R0", "R0"),
      participantId: "ptc_lead",
    };
    const { positions } = messageRelationships([
      { ...message("R0", "user"), role: "user" },
      lead1,
      reviewer1,
      reviewer2,
      lead2,
    ]);
    expect(positions.get("M1")).toEqual({
      first: true,
      last: true,
      avatarMessageId: "M1",
    });
    expect(positions.get("M2")).toEqual({
      first: true,
      last: false,
      avatarMessageId: "M3",
    });
    expect(positions.get("M3")).toEqual({
      first: false,
      last: true,
      avatarMessageId: "M3",
    });
    expect(positions.get("M4")).toEqual({
      first: true,
      last: true,
      avatarMessageId: "M4",
    });
  });

  it("quotes the root once when a different thread cuts the spine, then extends that segment", () => {
    const { replies } = messageRelationships([
      message("A", "a"),
      message("B", "b"),
      message("C", "c", "A", "A"),
      message("D", "d", "B", "B"),
      message("E", "e", "C", "A"),
      message("F", "f", "A", "A"),
    ]);
    expect(
      [...replies.values()].map((r) => [r.messageId, r.targetId, r.presentation])
    ).toEqual([
      ["C", "A", "line"],
      ["D", "B", "preview"],
      ["E", "A", "preview"],
      ["F", "E", "line"],
    ]);
  });

  it("prevents a later thread from containing an earlier continuation segment", () => {
    const { replies } = messageRelationships([
      message("PR", "user"),
      message("Slack", "user"),
      message("PR-reply", "router", "PR"),
      message("Linear", "user"),
      message("Slack-reply", "router", "Slack"),
      message("Linear-reply", "router", "Linear"),
    ]);
    expect([...replies.values()].map((r) => r.presentation)).toEqual([
      "line",
      "preview",
      "preview",
    ]);
  });

  it("uses one root preview for a paginated thread, even with different unloaded parents", () => {
    const { replies } = messageRelationships([
      message("D", "d", "B", "A"),
      message("E", "e", "C", "A"),
    ]);
    expect(replies.get("D")).toMatchObject({ targetId: "A", presentation: "preview" });
    expect(replies.get("E")).toMatchObject({ targetId: "D", presentation: "line" });
  });

  it("connects a member's reply to the message it answers, even before the owner names its root", () => {
    const pendingReply: ChatMessage = {
      ...message("R", "user", "B"),
      role: "user",
      source: "pending",
      threadRootMessageId: undefined,
    };
    const messages = [
      { ...message("A", "user"), role: "user" },
      message("B", "router", "A", "A"),
      pendingReply,
    ];
    const { replies } = messageRelationships(messages);
    expect(replies.get("R")).toEqual({
      messageId: "R",
      targetId: "B",
      sourceAnchorId: "R",
      targetAnchorId: "B",
      presentation: "line",
      fromMember: true,
    });
  });

  it("joins two Agent messages around a member's reply with one line", () => {
    const messages = [
      { ...message("A", "user"), role: "user" },
      message("B", "router", "A", "A"),
      { ...message("R", "user", "B", "A"), role: "user" },
      message("C", "router", "R", "A"),
    ];
    const { replies } = messageRelationships(messages);
    expect(replies.has("R")).toBe(false);
    expect(replies.get("C")).toMatchObject({
      targetId: "B",
      targetAnchorId: "B",
      presentation: "line",
    });
  });

  it("keeps the exact user anchor when adjacent user messages start different threads", () => {
    const { replies } = messageRelationships([
      { ...message("A", "user"), role: "user" },
      { ...message("B", "user"), role: "user" },
      message("C", "router", "A"),
    ]);
    expect(replies.get("C")?.targetAnchorId).toBe("A");
  });

  it("knows which messages a reply line runs down into, and whose row places it", () => {
    const { crossedByLine } = messageRelationships([
      message("A", "router"),
      message("other", "worker"),
      message("B", "router", "A", "A"),
      message("C", "worker-c", "B", "A"),
      message("unrelated", "worker"),
    ]);
    // A's line to B passes over the other thread's message into B, placed by
    // B; C extends the line from B. Neither the line's top nor what follows it
    // is crossed.
    expect(
      [...crossedByLine].map(([crossed, placedBy]) => [crossed, placedBy.messageId])
    ).toEqual([
      ["other", "B"],
      ["B", "B"],
      ["C", "C"],
    ]);
    // A member's reply hangs its line from under what it answers.
    const member = messageRelationships([
      { ...message("A", "user"), role: "user" },
      message("B", "router", "A", "A"),
      { ...message("R", "user", "B", "A"), role: "user" },
    ]);
    expect(member.crossedByLine.get("R")?.messageId).toBe("B");
  });

  it("breaks sender groups at timestamps without splitting the thread", () => {
    const { positions, replies } = messageRelationships(
      [
        message("A", "worker"),
        message("B", "worker", "A"),
        message("C", "router", "B", "A"),
      ],
      new Set(["B"])
    );
    expect(positions.get("A")?.last).toBe(true);
    expect(positions.get("B")?.first).toBe(true);
    expect(replies.get("B")).toMatchObject({ targetId: "A", presentation: "line" });
    expect(replies.get("C")).toMatchObject({ targetId: "B", presentation: "line" });
  });

  it("uses a preview when an unrelated left bubble blocks a bubble-inset Router line", () => {
    const routerMsg = (
      id: string,
      target?: string,
      root = target ?? id
    ): ChatMessage => ({
      ...message(id, "router", target, root),
      actorRole: "router",
    });
    const blocked = messageRelationships(
      [routerMsg("A"), routerMsg("unrelated"), routerMsg("B", "A", "A")],
      new Set(),
      "router"
    );
    expect(blocked.replies.get("B")).toMatchObject({
      targetId: "A",
      presentation: "preview",
    });
    expect(blocked.crossedByLine.size).toBe(0);

    // A user bubble sits on the right, so it does not obstruct the left-inset line.
    const pastUser = messageRelationships(
      [
        routerMsg("A"),
        { ...message("U", "user", "A", "A"), role: "user" },
        routerMsg("B", "U", "A"),
      ],
      new Set(),
      "router"
    );
    expect(pastUser.replies.get("B")).toMatchObject({
      targetId: "A",
      presentation: "line",
    });

    // When the avatar gutter is shown, the gutter line stays clear of bubbles.
    const withGutter = messageRelationships(
      [routerMsg("A"), routerMsg("unrelated"), routerMsg("B", "A", "A")],
      new Set(),
      "worker"
    );
    expect(withGutter.replies.get("B")).toMatchObject({
      targetId: "A",
      presentation: "line",
    });

    // A Router reply anchored to a user prompt past an unrelated left-side
    // assistant message would draw its vertical drop through that bubble/card,
    // so it falls back to a quoted preview in Home chat.
    const fromUserObstructed = messageRelationships(
      [
        { ...message("U", "user"), role: "user" },
        message("W", "worker-a"),
        routerMsg("B", "U", "U"),
      ],
      new Set(),
      "router"
    );
    expect(fromUserObstructed.replies.get("B")).toMatchObject({
      targetId: "U",
      presentation: "preview",
    });

    // Only right-side user messages between a user prompt and a Router reply
    // leave the left column clear, so the bracket line stays.
    const fromUserClear = messageRelationships(
      [
        { ...message("U", "user"), role: "user" },
        { ...message("U2", "user"), role: "user" },
        routerMsg("B", "U", "U"),
      ],
      new Set(),
      "router"
    );
    expect(fromUserClear.replies.get("B")).toMatchObject({
      targetId: "U",
      presentation: "line",
    });
  });

  it("quotes what a member's reply answers when another thread blocks its line", () => {
    const routerMsg = (
      id: string,
      target?: string,
      root = target ?? id
    ): ChatMessage => ({
      ...message(id, "router", target, root),
      actorRole: "router",
    });
    const thread = [
      routerMsg("A"),
      routerMsg("X"),
      { ...message("R", "user", "A", "A"), role: "user" as const },
    ];
    // Without Router threads, the member's reply connects only when its line is clear, as before them.
    expect(messageRelationships(thread, new Set(), "router").replies.has("R")).toBe(
      false
    );
    const blocked = messageRelationships(thread, new Set(), "router", {
      quoteBlockedMemberReplies: true,
    });
    expect(blocked.replies.get("R")).toEqual({
      messageId: "R",
      targetId: "A",
      sourceAnchorId: "R",
      targetAnchorId: "A",
      presentation: "preview",
      fromMember: true,
    });
    expect(blocked.crossedByLine.size).toBe(0);

    // The Router's answer to that reply still joins it with a line.
    const answered = messageRelationships(
      [
        routerMsg("A"),
        routerMsg("X"),
        { ...message("R", "user", "A", "A"), role: "user" },
        routerMsg("B", "R", "A"),
      ],
      new Set(),
      "router",
      { quoteBlockedMemberReplies: true }
    );
    expect(answered.replies.get("B")).toMatchObject({
      targetId: "R",
      presentation: "line",
    });
  });

  it("omits a cross-column connector line on a question-answer reply while keeping thread continuity", () => {
    const answer: ChatMessage = {
      ...message("A1", "user", "Q1", "Q1"),
      role: "user",
      parts: [
        { kind: "markdown", text: "Dismissed." },
        {
          kind: "question-answer",
          questionMessageId: "Q1",
          choiceIds: [],
          skipped: true,
        },
      ],
    };
    const { replies } = messageRelationships(
      [message("Q1", "router"), answer, message("R1", "router", "A1", "Q1")],
      new Set(),
      "router"
    );
    expect(replies.has("A1")).toBe(false);
    expect(replies.get("R1")).toMatchObject({
      targetId: "Q1",
      targetAnchorId: "Q1",
      presentation: "line",
    });
  });

  it("always uses a quoted preview targeting the exact replyToMessageId for collaborative Worker replies", () => {
    const aliceMsg: ChatMessage = {
      ...message("U_alice", "user"),
      role: "user",
      createdBy: "usr_alice",
      authorName: "Alice",
    };
    const bobMsg: ChatMessage = {
      ...message("U_bob", "user", "W1", "U_alice"),
      role: "user",
      createdBy: "usr_bob",
      authorName: "Bob",
    };
    const { replies } = messageRelationships(
      [
        aliceMsg,
        message("W1", "worker", "U_alice", "U_alice"),
        bobMsg,
        message("W2", "worker", "U_bob", "U_alice"),
      ],
      new Set(),
      "worker",
      { alwaysPreviewAssistantReplies: true }
    );
    expect(replies.get("W1")).toMatchObject({
      targetId: "U_alice",
      presentation: "preview",
    });
    expect(replies.get("W2")).toMatchObject({
      targetId: "U_bob",
      presentation: "preview",
    });
  });
});
